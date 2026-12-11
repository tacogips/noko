use super::*;

#[test]
fn budgeted_launcher_rejects_zero() {
    let root = tempfile::tempdir().unwrap();
    let context = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: root.path().into(),
        cwd: root.path().into(),
        app_root: root.path().into(),
        executable: root.path().join("noko"),
    };
    assert!(
        LocalDroneLauncher::new_with_token_limit(context, root.path().into(), None, 0).is_err()
    );
}

#[tokio::test]
async fn launcher_preserves_typed_answers_through_runner_bridge() {
    use noko_runner::library_events::{Interaction, LibraryEvent, LibraryEvents};
    let root = tempfile::tempdir().unwrap();
    let context = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: root.path().into(),
        cwd: root.path().into(),
        app_root: root.path().into(),
        executable: root.path().join("noko"),
    };
    let launcher = LocalDroneLauncher::new(context, root.path().into(), None, None);
    let drone: DroneId = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
    let attempt: AttemptId = 1_u64.try_into().unwrap();
    let bridge = LibraryEvents::new(noko_session::SessionId::new("test").unwrap(), 8);
    launcher
        .interactions
        .lock()
        .unwrap()
        .insert((drone, attempt), bridge.clone());
    let mut events = bridge.subscribe();
    for (answer, expected) in [
        (
            EscalationAnswer::OptionId("one".into()),
            serde_json::json!({"OptionId":"one"}),
        ),
        (
            EscalationAnswer::Text("one".into()),
            serde_json::json!({"Text":"one"}),
        ),
    ] {
        let request_id: EscalationRequestId =
            "018f0000-0000-7000-8000-000000000002".parse().unwrap();
        let request = bridge.request(
            request_id.to_string(),
            Interaction::Question {
                prompt: "choose".into(),
                options: vec!["one".into()],
            },
        );
        tokio::pin!(request);
        tokio::select! {
            _ = &mut request => panic!("request completed before answer"),
            event = events.recv() => assert!(matches!(event.unwrap(), LibraryEvent::Question { .. })),
        }
        launcher
            .answer(drone, attempt, request_id, answer)
            .await
            .unwrap();
        assert_eq!(request.await.unwrap(), expected);
    }
}

#[tokio::test]
async fn runner_events_map_to_progress_escalation_and_stall() {
    use noko_runner::library_events::{Interaction, LibraryEvent};
    use noko_runner::stall::watchdog::WatchdogOutcome;
    let (sink, mut receiver) = DroneEventSink::channel();
    let session_id = noko_session::SessionId::new("test").unwrap();
    let mut progress = false;
    let mut stalled = false;
    forward_event(
        &sink,
        LibraryEvent::NodeStarted {
            session_id: session_id.clone(),
        },
        &mut progress,
        &mut stalled,
    )
    .await
    .unwrap();
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Event(DroneEvent::FirstProgress))
    ));
    forward_event(
        &sink,
        LibraryEvent::Question {
            session_id: session_id.clone(),
            request_id: "request-1".into(),
            interaction: Interaction::Question {
                prompt: "Continue?".into(),
                options: vec!["yes".into()],
            },
        },
        &mut progress,
        &mut stalled,
    )
    .await
    .unwrap();
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Escalation {
            kind: EscalationKind::Question { .. },
            ..
        })
    ));
    forward_event(
        &sink,
        LibraryEvent::Stall {
            session_id: session_id.clone(),
            outcome: WatchdogOutcome::Rerun,
        },
        &mut progress,
        &mut stalled,
    )
    .await
    .unwrap();
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Event(DroneEvent::StallDetected))
    ));
    forward_event(
        &sink,
        LibraryEvent::NodeStarted { session_id },
        &mut progress,
        &mut stalled,
    )
    .await
    .unwrap();
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Event(DroneEvent::StallRecovered))
    ));
    forward_event(
        &sink,
        LibraryEvent::Stall {
            session_id: noko_session::SessionId::new("test").unwrap(),
            outcome: WatchdogOutcome::FailStalled,
        },
        &mut progress,
        &mut stalled,
    )
    .await
    .unwrap();
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Event(DroneEvent::StallDetected))
    ));
    assert!(matches!(
        receiver.recv().await,
        Some(DroneSignal::Event(DroneEvent::WatchdogTick(
            WatchdogBudget {
                nudges_used: 0,
                max_nudges: 0,
                restarts_used: 0,
                max_restarts: 0,
            }
        )))
    ));
}

#[test]
fn linked_worktree_common_directory_is_resolved() {
    let root = tempfile::tempdir().unwrap();
    let checkout = root.path().join("checkout");
    let linked = root.path().join("linked");
    std::fs::create_dir(&checkout).unwrap();
    let run = |dir: &Path, args: &[&str]| {
        let result = std::process::Command::new("/usr/bin/git")
            .env_clear()
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(result.status.success(), "git command failed");
    };
    run(&checkout, &["init", "-q"]);
    run(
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
    run(
        &checkout,
        &[
            "worktree",
            "add",
            "-q",
            "--detach",
            linked.to_str().unwrap(),
        ],
    );
    assert!(linked.join(".git").is_file());
    assert_eq!(
        git_common_dir(&linked, Path::new("/usr/bin/git")).unwrap(),
        checkout.join(".git").canonicalize().unwrap()
    );
}

#[test]
fn git_common_directory_uses_git_from_configured_path() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("custom-bin");
    let repo = root.path().join("repo");
    std::fs::create_dir(&bin).unwrap();
    std::fs::create_dir(&repo).unwrap();
    std::fs::create_dir(repo.join(".git")).unwrap();
    let git = bin.join("git");
    std::fs::write(&git, "#!/bin/sh\nprintf '.git\\n'\n").unwrap();
    std::fs::set_permissions(&git, std::fs::Permissions::from_mode(0o755)).unwrap();
    let environment = [("PATH".to_owned(), bin.to_string_lossy().into_owned())]
        .into_iter()
        .collect();
    let resolved = crate::composition::bots::git_executable(&environment).unwrap();
    assert_eq!(resolved, git);
    assert_eq!(
        git_common_dir(&repo, &resolved).unwrap(),
        repo.join(".git").canonicalize().unwrap()
    );
}

#[test]
fn fresh_repository_git_deny_targets_are_prepared() {
    let root = tempfile::tempdir().unwrap();
    let result = std::process::Command::new("/usr/bin/git")
        .env_clear()
        .arg("-C")
        .arg(root.path())
        .args(["init", "-q"])
        .output()
        .unwrap();
    assert!(result.status.success());
    let common = git_common_dir(root.path(), Path::new("/usr/bin/git")).unwrap();
    std::fs::remove_dir_all(common.join("hooks")).unwrap();
    std::fs::remove_dir_all(common.join("info")).unwrap();
    prepare_git_deny_targets(&common).unwrap();
    assert!(common.join("hooks").is_dir());
    assert!(common.join("info").is_dir());
    assert!(common.join("config.worktree").is_file());
    std::fs::write(common.join("config.worktree"), "existing").unwrap();
    prepare_git_deny_targets(&common).unwrap();
    assert_eq!(
        std::fs::read_to_string(common.join("config.worktree")).unwrap(),
        "existing"
    );
}

#[test]
fn readonly_policy_and_git_denies_are_projected() {
    let (policy, readonly) = sandbox_policy(
        &noko_tasks::TopicSandboxCeiling::default(),
        Path::new("/worktree"),
        Path::new("/repo/.git"),
        Path::new("/checkout"),
        false,
    )
    .unwrap();
    assert!(readonly);
    assert_eq!(policy.network, noko_sandbox::NetworkPolicy::Denied);
    assert!(policy.write_paths.is_empty());
    assert_eq!(
        policy.deny_write_paths,
        [
            "/repo/.git/config",
            "/repo/.git/config.worktree",
            "/repo/.git/hooks",
            "/repo/.git/info",
            "/checkout/.git/config",
        ]
        .map(PathBuf::from)
    );
}

#[test]
fn unsupported_executable_restrictions_fail_closed() {
    let ceiling = noko_tasks::TopicSandboxCeiling {
        allowed_executables: Some(vec!["git".into()]),
        ..Default::default()
    };
    assert!(
        sandbox_policy(
            &ceiling,
            Path::new("/w"),
            Path::new("/g"),
            Path::new("/c"),
            false
        )
        .is_err()
    );
}

#[test]
fn denied_executables_and_mutation_above_read_tier_fail_closed() {
    let paths = (Path::new("/w"), Path::new("/g"), Path::new("/c"));
    let denied = noko_tasks::TopicSandboxCeiling {
        denied_executables: vec!["git".into()],
        ..Default::default()
    };
    assert!(sandbox_policy(&denied, paths.0, paths.1, paths.2, false).is_err());
    let read_only = noko_tasks::TopicSandboxCeiling {
        max_tier: Some(noko_tasks::PluginTier::Read),
        ..Default::default()
    };
    assert!(sandbox_policy(&read_only, paths.0, paths.1, paths.2, true).is_err());
    assert!(sandbox_policy(&read_only, paths.0, paths.1, paths.2, false).is_ok());
}

#[test]
fn mutating_projection_grants_worktree_and_common_git_directory() {
    let (policy, readonly) = sandbox_policy(
        &noko_tasks::TopicSandboxCeiling::default(),
        Path::new("/worktree"),
        Path::new("/repo/.git"),
        Path::new("/checkout"),
        true,
    )
    .unwrap();
    assert!(!readonly);
    assert_eq!(
        policy.write_paths,
        [PathBuf::from("/worktree"), PathBuf::from("/repo/.git")]
    );
    assert_eq!(policy.deny_write_paths.len(), 5);
}
