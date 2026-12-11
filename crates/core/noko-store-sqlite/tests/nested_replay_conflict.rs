#![cfg(unix)]

use chrono::{TimeZone, Utc};
use noko_session::{
    ExecutionId, InvocationKey, MessageDeliveryKind, MessageLifecycleStatus, NestedInvocationKind,
    NestedInvocationStore, NestedJournalUpdate, NestedPublicationCommit, NestedReservation,
    SessionId, SessionSnapshot, SessionStatus, SnapshotLoader, StoreError, WorkflowMessage,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::model::{StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

#[test]
fn replay_rejects_divergent_message_in_incoming_snapshot() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let parent_id = SessionId::new("parent").unwrap();
    let execution_id = ExecutionId::new("execution").unwrap();
    let key = InvocationKey::derive(&parent_id, &execution_id, "branch");
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let parent = SessionSnapshot {
        session_id: parent_id.clone(),
        root_session_id: parent_id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let request = NestedReservation {
        key: key.clone(),
        parent_session_id: parent_id.clone(),
        source_step_execution_id: execution_id.clone(),
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: json!({}),
    };
    store
        .commit_nested_publication(&NestedPublicationCommit {
            parent_snapshot: parent.clone(),
            update: NestedJournalUpdate::Reserve(request),
        })
        .unwrap();
    let message = WorkflowMessage {
        communication_id: key.parent_communication_id().unwrap(),
        from_step_id: StepId::new("from").unwrap(),
        to_step_id: StepId::new("to").unwrap(),
        source_step_execution_id: execution_id,
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Fanout,
        payload: json!({"result": 1}),
        created_order: 1,
        created_at: time,
        transition_condition: None,
    };
    let update = NestedJournalUpdate::Deliver {
        key,
        message: message.clone(),
    };
    assert!(
        store
            .commit_nested_publication(&NestedPublicationCommit {
                parent_snapshot: parent.clone(),
                update: update.clone(),
            })
            .unwrap()
    );
    let mut divergent = message.clone();
    divergent.payload = json!({"result": 2});
    let mut incoming = parent;
    incoming.messages.push(divergent);
    assert!(matches!(
        store.commit_nested_publication(&NestedPublicationCommit {
            parent_snapshot: incoming,
            update,
        }),
        Err(StoreError::InvocationConflict)
    ));
    drop(store);
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(
        store.load_snapshot(&parent_id).unwrap().messages,
        vec![message]
    );
}
