use noko::composition::{Composition, drones::LocalDroneLauncher};
use noko_ai_agents::parity_overrides::{LauncherOverride, ParityOverrideInputs, ParityOverrides};
use noko_orchestrator::{
    archetypes::{ArchetypeKind, Archetypes},
    caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin, WorkspaceSnapshot,
    },
    launcher::{DroneEventSink, DroneLauncher, DroneSignal},
    receipt::DroneTerminalStatus,
    state::{DroneState, EscalationAnswer, EscalationKind, step_drone},
};
use std::{fs, os::unix::fs::PermissionsExt, path::Path, process::Command, time::Duration};
use tokio_util::sync::CancellationToken;

fn git(dir: &Path, args: &[&str]) {
    let output = Command::new("/usr/bin/git")
        .env_clear()
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn fixture(
    mode: &str,
    mutating: bool,
) -> (tempfile::TempDir, LocalDroneLauncher, ResolvedLaunchPlan) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let checkout = root.join("checkout");
    let worktree = root.join("worktree");
    let app = root.join("app");
    fs::create_dir(&checkout).unwrap();
    fs::create_dir(&app).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    git(&checkout, &["init", "-q"]);
    git(
        &checkout,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "initial",
        ],
    );
    git(
        &checkout,
        &[
            "worktree",
            "add",
            "-q",
            "--detach",
            worktree.to_str().unwrap(),
        ],
    );
    let git_output = Command::new("/usr/bin/xcrun")
        .args(["--find", "git"])
        .output()
        .unwrap();
    assert!(git_output.status.success());
    let git_path = std::str::from_utf8(&git_output.stdout).unwrap().trim();
    let bin = root.join("bin");
    fs::create_dir(&bin).unwrap();
    std::os::unix::fs::symlink(git_path, bin.join("git")).unwrap();
    let python_output = Command::new("/usr/bin/xcrun")
        .args(["--find", "python3"])
        .output()
        .unwrap();
    assert!(python_output.status.success());
    let python_path = std::str::from_utf8(&python_output.stdout).unwrap().trim();
    let script = include_str!("live_acp.py")
        .replacen(
            "#!/usr/bin/python3",
            &format!("#!/bin/sh\n'''exec' /usr/bin/env PYTHONHASHSEED=0 '{python_path}' \"$0\" \"$@\"\n' '''"),
            1,
        )
        .replace("__MODE__", &serde_json::to_string(mode).unwrap())
        .replace(
            "__CHECKOUT__",
            &serde_json::to_string(checkout.to_str().unwrap()).unwrap(),
        )
        .replace(
            "__WORKTREE__",
            &serde_json::to_string(worktree.to_str().unwrap()).unwrap(),
        )
        .replace("__GIT__", &serde_json::to_string(git_path).unwrap());
    let script_path = root.join("scripted-agent");
    fs::write(&script_path, script).unwrap();
    fs::set_permissions(&script_path, fs::Permissions::from_mode(0o700)).unwrap();
    let working = if mutating { &worktree } else { &checkout };
    let overrides = ParityOverrides::validate(
        ParityOverrideInputs {
            cursor: Some(LauncherOverride {
                launcher: script_path,
                working_dir: working.clone(),
            }),
            ..Default::default()
        },
        true,
    )
    .unwrap();
    let bound = Archetypes::load()
        .unwrap()
        .bind(
            if mutating {
                ArchetypeKind::CodeTask
            } else {
                ArchetypeKind::ShellCheck
            },
            noko_workflow::instance::Backend::CursorCliAgent,
            "bound-model",
        )
        .unwrap();
    let mut definition = bound.definition;
    if !mutating {
        assert_eq!(
            definition["nodes"][0]["agentToolPolicy"]["preset"],
            "shell-readonly"
        );
    }
    if mode == "stall" {
        definition["defaults"] = serde_json::json!({"stallRecovery": {
            "enabled": true, "checkIntervalSeconds": 5, "stallThresholdSeconds": 5,
            "strategy": "rerun", "maxHandoverRestarts": 0, "maxNudges": 0
        }});
    }
    let plan = ResolvedLaunchPlan {
        drone_id: "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Archetype,
        definition,
        definition_sha256: "0".repeat(64),
        payloads: bound.payloads,
        params: serde_json::json!({"prompt": "inspect"}),
        caps: WorkflowCaps {
            writes_workspace: mutating,
            ..Default::default()
        },
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: if mutating {
            WorkspaceSnapshot::Worktree {
                path: worktree,
                branch: "test".into(),
                base_commit: "initial".into(),
            }
        } else {
            WorkspaceSnapshot::None
        },
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let context = Composition {
        parity_overrides: overrides,
        env: [("PATH".into(), format!("{}:/usr/bin:/bin", bin.display()))]
            .into_iter()
            .collect(),
        home: root.clone(),
        cwd: checkout.clone(),
        app_root: app,
        executable: root.join("noko"),
    };
    (
        temp,
        LocalDroneLauncher::new(context, checkout, None, None),
        plan,
    )
}

async fn output(mode: &str, mutating: bool) -> serde_json::Value {
    let (_temp, launcher, plan) = fixture(mode, mutating);
    let (sink, _events) = DroneEventSink::channel();
    let outcome = launcher
        .launch(&plan, sink, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
    let output: serde_json::Value =
        serde_json::from_slice(&fs::read(outcome.output.path).unwrap()).unwrap();
    serde_json::from_str(output["text"].as_str().unwrap()).unwrap()
}

#[tokio::test]
async fn launcher_sandbox_restricts_live_drone_and_allows_commit() {
    assert_eq!(
        output("readonly", false).await,
        serde_json::json!({"workspace_write": false})
    );
    assert_eq!(
        output("mutating", true).await,
        serde_json::json!({"workspace_write": true, "config": false, "hooks": false, "info": false, "commit": true})
    );
}

#[tokio::test]
async fn launcher_maps_question_to_escalation_and_answer_resumes() {
    let (_temp, launcher, plan) = fixture("permission", false);
    let (sink, mut events) = DroneEventSink::channel();
    let run = launcher.launch(&plan, sink, CancellationToken::new());
    tokio::pin!(run);
    let request_id = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("launch ended before permission request: {result:?}"),
                signal = events.recv() => if let DroneSignal::Escalation { request_id, kind: EscalationKind::Permission { .. } } = signal.expect("event stream closed") {
                    break request_id;
                }
            }
        }
    }).await.unwrap();
    launcher
        .answer(
            plan.drone_id,
            plan.attempt,
            request_id,
            EscalationAnswer::OptionId("once".into()),
        )
        .await
        .unwrap();
    let outcome = tokio::time::timeout(Duration::from_secs(30), &mut run)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
}

#[tokio::test]
async fn launcher_maps_free_text_question_and_resumes() {
    let (_temp, launcher, plan) = fixture("question", false);
    let (sink, mut events) = DroneEventSink::channel();
    let run = launcher.launch(&plan, sink, CancellationToken::new());
    tokio::pin!(run);
    let request_id = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("launch ended before question: {result:?}"),
                signal = events.recv() => if let DroneSignal::Escalation { request_id, kind: EscalationKind::Question { prompt, options } } = signal.expect("event stream closed") {
                    assert_eq!(prompt, "What next?");
                    assert!(options.is_empty());
                    break request_id;
                }
            }
        }
    }).await.unwrap();
    launcher
        .answer(
            plan.drone_id,
            plan.attempt,
            request_id,
            EscalationAnswer::Text("continue".into()),
        )
        .await
        .unwrap();
    let outcome = tokio::time::timeout(Duration::from_secs(30), &mut run)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(outcome.terminal, DroneTerminalStatus::Completed);
}

#[tokio::test]
async fn launcher_stall_events_mapped() {
    let (_temp, launcher, plan) = fixture("stall", false);
    let (sink, mut events) = DroneEventSink::channel();
    let run = launcher.launch(&plan, sink, CancellationToken::new());
    tokio::pin!(run);
    let mut state = DroneState::Starting;
    tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            tokio::select! {
                result = &mut run => {
                    assert_eq!(result.unwrap_err().0, "Workflow execution failed");
                    break;
                },
                signal = events.recv() => if let DroneSignal::Event(event) = signal.expect("event stream closed") {
                    state = step_drone(state, &event);
                }
            }
        }
    })
    .await
    .unwrap();
    while let Ok(signal) = events.try_recv() {
        if let DroneSignal::Event(event) = signal {
            state = step_drone(state, &event);
        }
    }
    assert_eq!(state, DroneState::FailedStalled);
}
