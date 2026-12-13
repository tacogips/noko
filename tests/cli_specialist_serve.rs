use noko_sqlitex::turso::params;
use std::{
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &home)
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .current_dir(&home)
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn reconcile_modes_have_usage_errors() {
    let home = tempfile::tempdir().unwrap();
    for (flag, expected) in [
        (
            "--event-id",
            "delivery reconciliation requires --event-id, --expected-generation, and --remote-receipt-id",
        ),
        (
            "--task-id",
            "dispatch reconciliation requires --task-id, --request-id, --expected-version, --outcome, and --evidence",
        ),
    ] {
        let output = run(home.path(), &["specialist", "reconcile", flag, "invented"]);
        assert_eq!(output.status.code(), Some(2));
        assert!(String::from_utf8_lossy(&output.stderr).contains(expected));
    }
    let output = run(
        home.path(),
        &["specialist", "serve", "--event-id", "invented"],
    );
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("specialist reconcile"));
}

#[test]
fn reconcile_modes_update_fenced_state() {
    use noko_specialist::dispatch::{self, DispatchState, LaunchPhase};

    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("state");
    std::fs::create_dir(&root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let now = chrono::Utc::now();
    store
        .ingest_request("task-test", "actor-test", b"request", now)
        .unwrap();
    store
        .immediate(|tx| {
            noko_specialist::delivery::enqueue_tx(tx, "task-test", "matrix", "{}", now)?;
            let child = noko_session::model::SessionId::new("child-test")
                .map_err(|e| noko_specialist::store::SpecialistError::Store(e.to_string()))?;
            dispatch::reserve_dispatch_id_tx(tx, "dispatch-test", "task-test", &child)
        })
        .unwrap();
    let head = store
        .select_outbox_head("task-test", "matrix", now)
        .unwrap()
        .unwrap();
    let generation = store
        .begin_delivery(&head, now, now + chrono::Duration::minutes(1))
        .unwrap()
        .unwrap();
    assert!(store.mark_uncertain(head.seq, generation).unwrap());
    for phase in [
        LaunchPhase::LaunchAuthorized,
        LaunchPhase::MonitorBound,
        LaunchPhase::NodeStarted,
    ] {
        store.advance_launch_phase("dispatch-test", phase).unwrap();
    }
    store
        .immediate(|tx| {
            dispatch::finish_dispatch_tx(tx, "dispatch-test", DispatchState::RecoveryRequired)
        })
        .unwrap();

    let generation_arg = generation.to_string();
    let delivery = run(
        home.path(),
        &[
            "specialist",
            "reconcile",
            "--state-root",
            "state",
            "--event-id",
            &head.event_id,
            "--expected-generation",
            &generation_arg,
            "--remote-receipt-id",
            "receipt-test",
        ],
    );
    assert!(
        delivery.status.success(),
        "{}",
        String::from_utf8_lossy(&delivery.stderr)
    );
    let dispatch = run(
        home.path(),
        &[
            "specialist",
            "reconcile",
            "--state-root",
            "state",
            "--task-id",
            "task-test",
            "--request-id",
            "dispatch-test",
            "--expected-version",
            "0",
            "--outcome",
            "confirmed_no_effect",
            "--evidence",
            "test evidence",
        ],
    );
    assert!(
        dispatch.status.success(),
        "{}",
        String::from_utf8_lossy(&dispatch.stderr)
    );
    let (outbox, receipt, dispatch_state, task_state): (String, String, String, String) = store.immediate(|tx| {
        Ok(tx.connection().query_row("SELECT o.state,o.remote_receipt_id,d.state,t.state FROM specialist_outbox o JOIN specialist_dispatches d ON d.task_id=o.task_id JOIN specialist_tasks t ON t.task_id=o.task_id WHERE o.event_id=?1", params![&head.event_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)))?)
    }).unwrap();
    assert_eq!(
        (
            outbox.as_str(),
            receipt.as_str(),
            dispatch_state.as_str(),
            task_state.as_str()
        ),
        ("delivered", "receipt-test", "completed", "failed")
    );
}

#[test]
fn reconcile_modes_reject_non_integer_versions() {
    let home = tempfile::tempdir().unwrap();
    for (args, expected) in [
        (
            vec![
                "--event-id",
                "event-test",
                "--expected-generation",
                "invalid",
                "--remote-receipt-id",
                "receipt-test",
            ],
            "invalid --expected-generation",
        ),
        (
            vec![
                "--task-id",
                "task-test",
                "--request-id",
                "dispatch-test",
                "--expected-version",
                "invalid",
                "--outcome",
                "confirmed_no_effect",
                "--evidence",
                "test",
            ],
            "invalid --expected-version",
        ),
    ] {
        let mut command = vec!["specialist", "reconcile"];
        command.extend(args);
        let output = run(home.path(), &command);
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains(expected));
    }
}

#[test]
fn config_guards_and_redacts_credentials() {
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.json");
    std::fs::write(&config, r#"{"matrix":{"homeserver":"http://example.invalid","roomId":"room","accountId":"account","localUserId":"self","fixtureAccessToken":"invented-secret"}}"#).unwrap();
    let output = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--transport-config",
            "config.json",
        ],
    );
    assert!(!output.status.success());
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("Matrix homeserver must be an HTTPS URL"));
    assert!(!stderr.contains("invented-secret"));
    std::fs::write(&config, r#"{"matrix":{"homeserver":"https://example.invalid","roomId":"room","accountId":"account","localUserId":"self","fixtureAccessToken":"invented-secret"}}"#).unwrap();
    let output = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--transport-config",
            "config.json",
        ],
    );
    assert!(!output.status.success());
    assert!(!String::from_utf8_lossy(&output.stderr).contains("invented-secret"));
}

#[test]
fn service_rejects_held_lease() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("state");
    std::fs::create_dir(&root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    store.init_schema().unwrap();
    let now = chrono::Utc::now();
    store
        .acquire_lease(
            "noko-specialist",
            "test-holder",
            now,
            now + chrono::Duration::minutes(1),
        )
        .unwrap()
        .unwrap();
    let output = run(
        home.path(),
        &["specialist", "serve", "--once", "--state-root", "state"],
    );
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("specialist service lease is held"));
}

#[cfg(unix)]
#[test]
fn interrupt_stops_service_and_releases_lease() {
    let home = tempfile::tempdir().unwrap();
    // Create the store before starting concurrent processes to avoid racing its initial setup.
    let initialized = run(
        home.path(),
        &["specialist", "serve", "--once", "--state-root", "state"],
    );
    assert!(
        initialized.status.success(),
        "{}",
        String::from_utf8_lossy(&initialized.stderr)
    );
    let canonical_home = home.path().canonicalize().unwrap();
    // Keep one open connection; opening a second CLI concurrently races filesystem probes.
    let db = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&canonical_home.join("state")).unwrap(),
    );
    let store = noko_specialist::store::SqliteSpecialistStore::new(&db);
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &canonical_home)
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .current_dir(&canonical_home)
        .args(["specialist", "serve", "--state-root", "state"])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
    loop {
        if child.try_wait().unwrap().is_some() {
            let output = child.wait_with_output().unwrap();
            panic!(
                "service exited early: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
        let held = store.immediate(|tx| {
            Ok(tx.connection().query_row(
                "SELECT holder IS NOT NULL FROM specialist_service_leases WHERE name='noko-specialist'",
                [], |row| row.get::<_, i64>(0).map(|v| v != 0),
            )?)
        }).unwrap();
        if held {
            break;
        }
        if std::time::Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("service did not acquire lease");
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(
        Command::new("kill")
            .args(["-INT", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    assert!(child.wait().unwrap().success());
    let output = run(
        home.path(),
        &["specialist", "serve", "--once", "--state-root", "state"],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn lane_failure_redacts_token_from_both_streams() {
    let home = tempfile::tempdir().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    listener.set_nonblocking(true).unwrap();
    let server = std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
        loop {
            if listener.accept().is_ok() {
                return true;
            }
            if std::time::Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    });
    let config = serde_json::json!({"matrix":{"homeserver":format!("https://{address}"),"roomId":"room","accountId":"account","localUserId":"self","accessTokenEnvironment":"TEST_MATRIX_TOKEN"}});
    std::fs::write(home.path().join("config.json"), config.to_string()).unwrap();
    let canonical_home = home.path().canonicalize().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &canonical_home)
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .env("TEST_MATRIX_TOKEN", "invented-secret-token")
        .current_dir(&canonical_home)
        .args([
            "specialist",
            "serve",
            "--once",
            "--transport-config",
            "config.json",
        ])
        .output()
        .unwrap();
    assert!(
        server.join().unwrap(),
        "service did not reach the loopback stub: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("specialist serve failed: <redacted>")
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains("invented-secret-token"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("invented-secret-token"));
}

#[test]
fn credential_sources_have_specific_guard_errors() {
    let home = tempfile::tempdir().unwrap();
    let base = serde_json::json!({"matrix":{"homeserver":"https://example.invalid","roomId":"room","accountId":"account","localUserId":"self","accessTokenEnvironment":"TEST_MATRIX_TOKEN","fixtureAccessToken":"invented-token"}});
    std::fs::write(home.path().join("config.json"), base.to_string()).unwrap();
    let live = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--transport-config",
            "config.json",
        ],
    );
    assert!(
        String::from_utf8_lossy(&live.stderr)
            .contains("Matrix transport requires exactly one token source")
    );
    let mock = run(
        home.path(),
        &[
            "specialist",
            "serve",
            "--once",
            "--transport-config",
            "config.json",
            "--mock-scenario",
            "unused.json",
        ],
    );
    assert!(
        String::from_utf8_lossy(&mock.stderr)
            .contains("mock scenario cannot select a live Matrix credential")
    );
}
