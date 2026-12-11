use std::io::{Read, Write};
use std::sync::Arc;

use noko_session::{
    ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore, store::RuntimeTx,
};

// Run in a child process so exiting simulates an owner crash: the OS releases
// the lock without running the lease destructor or deleting the directory.
#[test]
#[ignore = "fixture is started by the serve sweep test"]
fn native_state_serve_crashed_owner_fixture() {
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input).unwrap();
    let (base, session): (String, String) = serde_json::from_str(&input).unwrap();
    let (_, lease) = noko_adapter::create_native_state_lease(
        std::path::Path::new(&base),
        &SessionId::new(session).unwrap(),
        &ExecutionId::new("execution").unwrap(),
        Arc::new(noko_adapter::NativeLifecycle::default()),
    )
    .unwrap();
    std::mem::forget(lease);
    std::process::exit(0);
}

#[test]
fn native_state_serve_startup_sweep_uses_sqlite_session_status() {
    let root = tempfile::tempdir().unwrap();
    let app = root.path().canonicalize().unwrap().join("app");
    let base = app.join("native-state");
    std::fs::create_dir_all(&base).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [&app, &base] {
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    let db = root.path().join("sessions");
    std::fs::create_dir(&db).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&db, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&db.canonicalize().unwrap()).unwrap(),
    );
    for (id, status) in [
        ("terminal", SessionStatus::Completed),
        ("live", SessionStatus::Running),
        ("suspended", SessionStatus::Suspended),
    ] {
        let session = SessionId::new(id).unwrap();
        let now = chrono::Utc::now();
        store
            .save(&SessionSnapshot {
                session_id: session.clone(),
                root_session_id: session,
                parent_session_id: None,
                workflow_id: noko_workflow::model::WorkflowId::new("workflow").unwrap(),
                status,
                failure_kind: None,
                current_step_id: None,
                created_at: now,
                updated_at: now,
                executions: vec![],
                messages: vec![],
                variables: serde_json::json!({}),
                recovery_lineage: None,
                metadata: serde_json::json!({}),
            })
            .unwrap();
    }
    for id in ["terminal", "unknown", "live", "suspended"] {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("native_state_serve_crashed_owner_fixture")
            .arg("--ignored")
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let input = serde_json::to_vec(&(base.to_str().unwrap(), id)).unwrap();
        child.stdin.take().unwrap().write_all(&input).unwrap();
        assert!(child.wait().unwrap().success());
    }
    let path_for = |id: &str| {
        std::fs::read_dir(&base)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| {
                let marker: serde_json::Value =
                    serde_json::from_slice(&std::fs::read(path.join("owner.json")).unwrap())
                        .unwrap();
                marker["sessionId"] == id
            })
            .unwrap()
    };
    let terminal = path_for("terminal");
    let unknown = path_for("unknown");
    let live = path_for("live");
    let suspended = path_for("suspended");
    // A stale terminal status alone must never allow the sweep to remove state
    // while its owner still holds the lease lock.
    let (locked_path, mut locked_lease) = noko_adapter::create_native_state_lease(
        &base,
        &SessionId::new("terminal").unwrap(),
        &ExecutionId::new("locked-execution").unwrap(),
        Arc::new(noko_adapter::NativeLifecycle::default()),
    )
    .unwrap();
    assert_eq!(super::sweep_native_state(&app, &store).unwrap(), 2);
    assert!(!terminal.exists());
    assert!(!unknown.exists());
    assert!(live.exists());
    assert!(suspended.exists());
    assert!(locked_path.exists());

    // Deletion is the store's explicit abandonment signal for a suspended
    // session. A later startup sweep must reclaim its unlocked state.
    store
        .transaction(|tx| tx.delete_family_tx(&[SessionId::new("suspended").unwrap()]))
        .unwrap();
    assert_eq!(super::sweep_native_state(&app, &store).unwrap(), 1);
    assert!(!suspended.exists());
    assert!(live.exists());
    assert!(locked_path.exists());
    locked_lease.mark_terminal();
    drop(locked_lease);
    assert!(!locked_path.exists());
}
