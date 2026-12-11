#![cfg(unix)]
use chrono::Utc;
use noko_session::{ExecutionId, RuntimeTx, SessionId, SessionSnapshot, SessionStatus, StoreError};
use noko_store_sqlite::{
    SqliteStore,
    backend_events::{append_backend_event_in, recent_backend_events_in},
    schema,
};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

fn fixture() -> (tempfile::TempDir, SqliteStore, SessionSnapshot, ExecutionId) {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/IMPL-07/backend-events-tests");
    std::fs::create_dir_all(&root).unwrap();
    let dir = tempfile::tempdir_in(root).unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
    let id = SessionId::new("session").unwrap();
    let now = Utc::now();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .create_owned_snapshot(&snapshot, "owner", "workflow")
        .unwrap();
    (dir, store, snapshot, ExecutionId::new("execution").unwrap())
}

#[test]
fn append_keeps_trailing_window() {
    let (_dir, store, snapshot, execution) = fixture();
    store
        .immediate_transaction(|tx| {
            for i in 1..=25 {
                assert_eq!(
                    append_backend_event_in(
                        tx,
                        &snapshot.session_id,
                        &execution,
                        &i.to_string(),
                        20
                    )?,
                    i
                );
            }
            let events = recent_backend_events_in(tx, &snapshot.session_id, &execution)?;
            assert_eq!(events, (6..=25).map(|i| json!(i)).collect::<Vec<_>>());
            Ok(())
        })
        .unwrap();
}

#[test]
fn rejects_oversize() {
    let (_dir, store, snapshot, execution) = fixture();
    for (event, keep) in [("x".repeat(4097), 20), ("{}".into(), 0)] {
        assert!(matches!(
            store.immediate_transaction(|tx| append_backend_event_in(
                tx,
                &snapshot.session_id,
                &execution,
                &event,
                keep
            )),
            Err(StoreError::InvalidId)
        ));
    }
}

#[test]
fn snapshot_delete_cascades() {
    let (_dir, store, snapshot, execution) = fixture();
    store
        .immediate_transaction(|tx| {
            append_backend_event_in(tx, &snapshot.session_id, &execution, "{}", 20)?;
            assert_eq!(
                tx.delete_family_tx(std::slice::from_ref(&snapshot.session_id))?,
                1
            );
            assert!(recent_backend_events_in(tx, &snapshot.session_id, &execution)?.is_empty());
            Ok(())
        })
        .unwrap();
}
