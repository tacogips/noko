use std::sync::Arc;

use noko_adapter::{
    NativeLifecycle, NativeStateLease, create_native_state_lease, sweep_native_state,
};
use noko_session::{
    ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore, StoreError,
    store::RuntimeTx,
};

#[test]
fn native_state_lease_terminal_removes_directory() {
    for _status in ["completed", "failed", "cancelled"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_owned();
        let mut lease = NativeStateLease::new(
            ExecutionId::new("execution-1").unwrap(),
            Arc::new(NativeLifecycle::default()),
            dir,
        );
        lease.mark_terminal();
        drop(lease);
        assert!(!path.exists());
    }
}

#[test]
fn native_state_lease_suspended_retains_directory_until_completion() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_owned();
    let lifecycle = Arc::new(NativeLifecycle::default());
    let execution = ExecutionId::new("execution-1").unwrap();
    drop(NativeStateLease::new(
        execution.clone(),
        lifecycle.clone(),
        dir,
    ));
    assert!(path.exists());
    lifecycle.complete_execution(&execution);
    assert!(!path.exists());
}

// Spawned by the following test: simulate a host crash after a suspended
// execution transfers its lease to the host lifecycle. The OS releases its
// advisory lock but no Rust destructor removes the state directory.
#[test]
fn native_suspended_crash_fixture() {
    let Some(base) = std::env::var_os("NOKO_TEST_NATIVE_CRASH_BASE") else {
        return;
    };
    let session = std::env::var("NOKO_TEST_NATIVE_CRASH_SESSION").unwrap();
    let lifecycle = Arc::new(NativeLifecycle::default());
    let (_, lease) = create_native_state_lease(
        std::path::Path::new(&base),
        &SessionId::new(session).unwrap(),
        &ExecutionId::new("execution-1").unwrap(),
        lifecycle,
    )
    .unwrap();
    std::mem::forget(lease);
    std::process::exit(0);
}

#[test]
fn native_sweep_preserves_live_suspended_and_reclaims_abandoned_suspended() {
    let base = tempfile::tempdir().unwrap();
    let db_root = tempfile::tempdir().unwrap();
    let base_path = base.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&base_path, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(db_root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&db_root.path().canonicalize().unwrap()).unwrap(),
    );
    for (id, status) in [
        ("suspended-live", SessionStatus::Suspended),
        ("suspended-terminal", SessionStatus::Completed),
        ("suspended-unknown", SessionStatus::Suspended),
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
    for session in ["suspended-live", "suspended-terminal", "suspended-unknown"] {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "native_lifecycle::native_suspended_crash_fixture",
            ])
            .env("NOKO_TEST_NATIVE_CRASH_BASE", &base_path)
            .env("NOKO_TEST_NATIVE_CRASH_SESSION", session)
            .status()
            .unwrap();
        assert!(status.success());
    }
    // Deleting a suspended session is the explicit abandonment signal. Its
    // crashed owner's lock has been released, so startup can reclaim it.
    store
        .transaction(|tx| tx.delete_family_tx(&[SessionId::new("suspended-unknown").unwrap()]))
        .unwrap();
    assert_eq!(std::fs::read_dir(base.path()).unwrap().count(), 3);
    let mut seen = Vec::new();
    let removed = sweep_native_state(base.path(), |session| {
        seen.push(session.as_str().to_owned());
        match store.load(session) {
            Ok(snapshot) => Ok(snapshot.status.is_terminal()),
            Err(StoreError::NotFound) => Ok(true),
            Err(error) => Err(error.to_string()),
        }
    })
    .unwrap();
    seen.sort();
    assert_eq!(
        seen,
        ["suspended-live", "suspended-terminal", "suspended-unknown"]
    );
    assert_eq!(removed, 2);
    let paths: Vec<_> = std::fs::read_dir(base.path())
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    assert_eq!(paths.len(), 1);
    let owner: serde_json::Value =
        serde_json::from_slice(&std::fs::read(paths[0].join("owner.json")).unwrap()).unwrap();
    assert_eq!(owner["sessionId"], "suspended-live");
}
