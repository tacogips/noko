use chrono::{TimeZone, Utc};
use noko_session::{FailureKind, SessionId, SessionSnapshot, SessionStatus, SessionStore};
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;
use std::process::Command;

#[test]
fn reconcile_marks_stale_unlocked_running_session_failed() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let session_dir = root.join("sessions");
    std::fs::create_dir(&session_dir).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&session_dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(&session_dir).unwrap());
    let id = SessionId::new("orphan").unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("fixture").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    store
        .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
        .unwrap();
    drop(store);

    // No runner exists or holds the execution lock for this persisted session.
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(&root)
        .args([
            "session",
            "reconcile",
            "--apply",
            "--session",
            "orphan",
            "--session-store",
        ])
        .arg(&session_dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["sessions"][0]["sessionId"], "orphan");
    assert_eq!(result["sessions"][0]["applied"], true);
    assert_eq!(result["sessions"][0]["reason"], "reconciled");
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(&session_dir).unwrap());
    let recovered = store.load(&id).unwrap();
    assert_eq!(recovered.status, SessionStatus::Failed);
    assert_eq!(recovered.failure_kind, Some(FailureKind::Stalled));
}
