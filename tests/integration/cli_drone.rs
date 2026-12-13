use noko_orchestrator::{
    caps::{LaunchDigest, WorkflowOrigin},
    db,
    state::{DroneRecord, DroneState, DroneStore, Placement},
};
use std::{
    path::Path,
    process::{Command, Output},
    sync::Arc,
};
const ID: &str = "018f0000-0000-7000-8000-000000000001";
fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .output()
        .unwrap()
}
fn seed(home: &Path, state: DroneState, origin: WorkflowOrigin) {
    seed_with_id(home, ID, state, origin);
}
fn seed_with_id(home: &Path, id: &str, state: DroneState, origin: WorkflowOrigin) {
    let clock = Arc::new(noko_clock::SystemClock);
    let path = home
        .canonicalize()
        .unwrap()
        .join(".noko/nokoapp/bot/orchestrator.sqlite");
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock,
        noko_redact::Redactor::new(),
    );
    store
        .create(&DroneRecord {
            id: id.parse().unwrap(),
            topic: "topic:general".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state,
            placement: Placement::Local,
            origin,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: "2026-01-01T00:00:00Z".into(),
            updated_at: "2026-01-01T00:00:00Z".into(),
        })
        .unwrap();
}
#[test]
fn drone_list_filters_status() {
    let home = tempfile::tempdir().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    for (status, expected) in [("running", 1), ("failed", 0)] {
        let out = run(
            home.path(),
            &["drone", "list", "--status", status, "--output", "json"],
        );
        assert!(out.status.success(), "{out:?}");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap()["drones"]
                .as_array()
                .unwrap()
                .len(),
            expected
        );
    }
}
#[test]
fn drone_status_json_schema() {
    let home = tempfile::tempdir().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    let out = run(home.path(), &["drone", "status", ID, "--output", "json"]);
    assert!(out.status.success(), "{out:?}");
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(value["record"]["id"], ID);
    assert_eq!(value["record"]["state"], "Running");
    for key in [
        "latest_progress",
        "pending_escalations",
        "receipt",
        "output_ref",
    ] {
        assert!(value.get(key).is_some());
    }
}
#[test]
fn drone_answer_requires_exactly_one_of_option_text() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["drone", "answer", ID, "--request", "r"],
        vec![
            "drone",
            "answer",
            ID,
            "--request",
            "r",
            "--option",
            "a",
            "--text",
            "b",
        ],
    ] {
        assert_eq!(run(home.path(), &args).status.code(), Some(2));
    }
}
#[test]
fn drone_answer_without_host_exit1() {
    let home = tempfile::tempdir().unwrap();
    let out = run(
        home.path(),
        &["drone", "answer", ID, "--request", "r", "--text", "a"],
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).contains("no Main Bot host is running"));
}
#[test]
fn drone_cancel_without_host_exit1() {
    let home = tempfile::tempdir().unwrap();
    let out = run(home.path(), &["drone", "cancel", ID]);
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stderr).contains("no Main Bot host is running"));
}
#[test]
fn drone_export_workflow_only_for_generated() {
    let home = tempfile::tempdir().unwrap();
    seed(
        home.path(),
        DroneState::Completed,
        WorkflowOrigin::Registered,
    );
    let out = run(
        home.path(),
        &["drone", "status", ID, "--export-workflow", "export"],
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(!home.path().join("export/generated/workflow.json").exists());

    let generated_id = "018f0000-0000-7000-8000-000000000002";
    seed_with_id(
        home.path(),
        generated_id,
        DroneState::Completed,
        WorkflowOrigin::Generated,
    );
    let source = home.path().join(format!(
        ".noko/nokoapp/drones/{generated_id}/attempts/1/workflow/workflow.json"
    ));
    std::fs::create_dir_all(source.parent().unwrap()).unwrap();
    let workflow = b"{\"nodes\":[],\"synthetic\":true}\n";
    std::fs::write(source, workflow).unwrap();
    let out = run(
        home.path(),
        &[
            "drone",
            "status",
            generated_id,
            "--export-workflow",
            "export",
        ],
    );
    assert!(out.status.success(), "{out:?}");
    assert_eq!(
        std::fs::read(home.path().join("export/generated/workflow.json")).unwrap(),
        workflow
    );
}
#[test]
fn drone_approve_single_resolution() {
    use noko_orchestrator::{
        approval::{ApprovalAuthority, ApprovalDecision, PersonaApprovalFlags},
        caps::{Executor, LaunchInputs, ResolvedLaunchPlan, WorkspaceSnapshot},
        resolver::derive_caps,
    };
    let home = tempfile::tempdir().unwrap();
    let clock = noko_clock::SystemClock;
    let path = home
        .path()
        .canonicalize()
        .unwrap()
        .join(".noko/nokoapp/bot/orchestrator.sqlite");
    let mut auth = ApprovalAuthority::new(
        db::open(&path, &clock).unwrap(),
        &clock,
        noko_redact::Redactor::new(),
    );
    let definition = serde_json::json!({"nodes":[{"id":"one","kind":"agent","agentSandbox":"workspace-write","agentToolPolicy":{"preset":"none"}}]});
    let sha = ring::digest::digest(
        &ring::digest::SHA256,
        &serde_json::to_vec(&{
            // Match the production canonical (key-sorted) definition digest.
            let mut canonical = definition.clone();
            canonical.sort_all_objects();
            canonical
        })
        .unwrap(),
    )
    .as_ref()
    .iter()
    .map(|b| format!("{b:02x}"))
    .collect::<String>();
    let inputs = LaunchInputs {
        payloads: Default::default(),
        workflow_sha256: sha,
        params: serde_json::json!({}),
        workspace_snapshot: WorkspaceSnapshot::None,
        executor: Executor::Local,
        effective_policy: Default::default(),
    };
    let plan = ResolvedLaunchPlan {
        drone_id: ID.parse().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:general".parse().unwrap(),
        origin: WorkflowOrigin::Generated,
        definition: definition.clone(),
        definition_sha256: inputs.workflow_sha256.clone(),
        payloads: Default::default(),
        params: inputs.params.clone(),
        caps: derive_caps(&definition),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: inputs.effective_policy.clone(),
        workspace: inputs.workspace_snapshot.clone(),
        executor: inputs.executor.clone(),
        previous_outputs: vec![],
        digest: LaunchDigest::compute(&inputs).unwrap(),
    };
    let ApprovalDecision::HumanRequired(id) = auth
        .evaluate(&plan, &PersonaApprovalFlags::default())
        .unwrap()
    else {
        panic!("expected proposal")
    };
    let id = id.to_string();
    let out = run(home.path(), &["drone", "approve", &id]);
    assert!(out.status.success(), "{out:?}");
    let again = run(home.path(), &["drone", "approve", &id, "--reject"]);
    assert_eq!(again.status.code(), Some(1));
    let db = db::open(&path, &clock).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM inbox WHERE kind_json LIKE '%ContinueApproved%'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn drone_status_text_is_readable() {
    let home = tempfile::tempdir().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    for args in [
        vec!["drone", "status", ID],
        vec!["drone", "status", ID, "--output", "text"],
    ] {
        let out = run(home.path(), &args);
        assert!(out.status.success(), "{out:?}");
        let text = String::from_utf8(out.stdout).unwrap();
        assert!(text.contains(&format!("Drone: {ID}")));
        assert!(text.contains("Status: Running"));
        assert!(serde_json::from_str::<serde_json::Value>(&text).is_err());
    }
}

#[test]
fn drone_list_filters_topic() {
    let home = tempfile::tempdir().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    for (topic, expected) in [("general", 1), ("other", 0)] {
        let out = run(
            home.path(),
            &["drone", "list", "--topic", topic, "--output", "json"],
        );
        assert!(out.status.success(), "{out:?}");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap()["drones"]
                .as_array()
                .unwrap()
                .len(),
            expected
        );
    }
}

#[test]
fn drone_answer_and_cancel_with_host() {
    use noko_orchestrator::{
        host::BotHostLease,
        inbox::{Inbox, InboxCommand},
        state::{EscalationKind, EscalationRecord, EscalationStatus},
    };
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap().join(".noko/nokoapp");
    let _host = BotHostLease::try_acquire(&root).unwrap().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    let clock = Arc::new(noko_clock::SystemClock);
    let path = root.join("bot/orchestrator.sqlite");
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    for request in ["option-request", "text-request"] {
        store
            .create_escalation(&EscalationRecord {
                drone: ID.parse().unwrap(),
                attempt: 1_u64.try_into().unwrap(),
                request_id: request.parse().unwrap(),
                kind: EscalationKind::Question {
                    prompt: "choose".into(),
                    options: vec!["yes".into(), "no".into()],
                },
                status: EscalationStatus::Pending,
            })
            .unwrap();
    }
    store
        .create_escalation(&EscalationRecord {
            drone: ID.parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            request_id: "retry-request".parse().unwrap(),
            kind: EscalationKind::StallExhausted,
            status: EscalationStatus::Pending,
        })
        .unwrap();
    let bad = run(
        home.path(),
        &[
            "drone",
            "answer",
            ID,
            "--request",
            "option-request",
            "--option",
            "bad",
        ],
    );
    assert_eq!(bad.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&bad.stderr).contains("yes, no"));
    for args in [
        vec![
            "drone",
            "answer",
            ID,
            "--request",
            "option-request",
            "--option",
            "yes",
        ],
        vec![
            "drone",
            "answer",
            ID,
            "--request",
            "text-request",
            "--text",
            "yes",
        ],
        vec![
            "drone",
            "answer",
            ID,
            "--request",
            "retry-request",
            "--option",
            "retry",
        ],
    ] {
        let out = run(home.path(), &args);
        assert!(out.status.success(), "{out:?}");
    }
    let inbox = Inbox::new(db::open(&path, clock.as_ref()).unwrap(), clock.clone()).unwrap();
    let first = inbox.claim_next(_host.host_id()).unwrap().unwrap();
    let second = inbox.claim_next(_host.host_id()).unwrap().unwrap();
    let third = inbox.claim_next(_host.host_id()).unwrap().unwrap();
    assert!(matches!(
        first.command,
        InboxCommand::Answer {
            answer: noko_orchestrator::inbox::InboxAnswer::Typed(
                noko_orchestrator::state::EscalationAnswer::OptionId(_)
            ),
            ..
        }
    ));
    assert!(matches!(
        second.command,
        InboxCommand::Answer {
            answer: noko_orchestrator::inbox::InboxAnswer::Typed(
                noko_orchestrator::state::EscalationAnswer::Text(_)
            ),
            ..
        }
    ));
    assert!(matches!(third.command, InboxCommand::Answer {
        answer: noko_orchestrator::inbox::InboxAnswer::Typed(
            noko_orchestrator::state::EscalationAnswer::OptionId(ref id)
        ), ..
    } if id == "retry"));
    let out = run(home.path(), &["drone", "cancel", ID]);
    assert!(out.status.success(), "{out:?}");
    assert_eq!(
        store.get(ID.parse().unwrap()).unwrap().unwrap().state,
        DroneState::Cancelling
    );
}

#[test]
fn drone_follow_streams_completed_output() {
    use noko_orchestrator::{
        output_ref::OutputStore,
        receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    };
    let home = tempfile::tempdir().unwrap();
    seed(home.path(), DroneState::Running, WorkflowOrigin::Registered);
    let root = home.path().canonicalize().unwrap().join(".noko/nokoapp");
    let path = root.join("bot/orchestrator.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let mut output_store =
        OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let placeholder = "018f0000-0000-7000-8000-000000000099".parse().unwrap();
    let receipt = DroneCompletionReceipt {
        drone_id: ID.parse().unwrap(),
        topic: "topic:general".parse().unwrap(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: placeholder,
    };
    let body = "streamed output\n".repeat(5000);
    let output = output_store
        .commit_default(
            ID.parse().unwrap(),
            1_u64.try_into().unwrap(),
            &"topic:general".parse().unwrap(),
            "text/plain",
            body.as_bytes(),
            receipt,
        )
        .unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["drone", "status", ID, "--follow"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(
        child.try_wait().unwrap().is_none(),
        "follow exited before the state change"
    );
    let database = db::open(&path, clock.as_ref()).unwrap();
    let json: String = database
        .connection()
        .query_row("SELECT record_json FROM drones WHERE id=?1", [ID], |r| {
            r.get(0)
        })
        .unwrap();
    let mut record: DroneRecord = serde_json::from_str(&json).unwrap();
    record.state = DroneState::Completed;
    record.output_ref = Some(output);
    database
        .connection()
        .execute(
            "UPDATE drones SET record_json=?1 WHERE id=?2",
            [serde_json::to_string(&record).unwrap().as_str(), ID],
        )
        .unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "{result:?}");
    assert_eq!(result.stdout, body.as_bytes());
}
