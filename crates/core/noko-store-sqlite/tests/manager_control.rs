#![cfg(unix)]

use chrono::{TimeZone, Utc};
use noko_session::{
    CommunicationId, ExecutionId, MessageDeliveryKind, MessageLifecycleStatus, SessionId,
    SessionSnapshot, SessionStatus, SnapshotLoader, StoreError, WorkflowMessage,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, manager_control::ManagerPublication, schema};
use noko_workflow::model::{StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

#[test]
fn manager_publication_reopens_and_deduplicates_with_owner_isolation() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let id = SessionId::new("manager-test").unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Suspended,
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
    store
        .create_owned_snapshot(&snapshot, "owner", "workflow")
        .unwrap();
    let message = WorkflowMessage {
        communication_id: CommunicationId::new("message-1").unwrap(),
        from_step_id: StepId::new("from").unwrap(),
        to_step_id: StepId::new("to").unwrap(),
        source_step_execution_id: ExecutionId::new("step-exec").unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: json!({"message": "hello"}),
        created_order: 1,
        created_at: time,
        transition_condition: None,
    };
    let request = json!({"message": "hello"});
    let mut publication = ManagerPublication {
        owner: "owner",
        workflow_id: "workflow",
        expected: &snapshot,
        operation: "send",
        manager_session_id: Some("manager-1"),
        idempotency_key: Some("key"),
        request: &request,
        message: &message,
    };
    assert!(
        !store
            .publish_manager_message(&publication)
            .unwrap()
            .replayed
    );
    assert!(
        store
            .publish_manager_message(&publication)
            .unwrap()
            .replayed
    );
    let conflict = json!({"message": "different"});
    publication.request = &conflict;
    assert!(matches!(
        store.publish_manager_message(&publication),
        Err(StoreError::InvocationConflict)
    ));
    publication.owner = "foreign";
    assert!(matches!(
        store.publish_manager_message(&publication),
        Err(StoreError::NotFound)
    ));
    publication.owner = "owner";
    publication.idempotency_key = Some("");
    assert!(matches!(
        store.publish_manager_message(&publication),
        Err(StoreError::InvalidId)
    ));
    publication.idempotency_key = Some("key");
    publication.workflow_id = "other";
    assert!(matches!(
        store.publish_manager_message(&publication),
        Err(StoreError::NotFound)
    ));
    assert_eq!(
        store.manager_claim(&id, "owner").unwrap().as_deref(),
        Some("manager-1")
    );
    assert_eq!(
        store.manager_session("manager-1", "owner").unwrap(),
        Some(id.clone())
    );
    assert_eq!(store.manager_session("manager-1", "foreign").unwrap(), None);
    publication.workflow_id = "workflow";
    publication.manager_session_id = Some("different-manager");
    assert!(
        matches!(store.publish_manager_message(&publication), Err(StoreError::Backend(message)) if message == "MANAGER_SESSION_MISMATCH")
    );
    let other_id = SessionId::new("other-owner-session").unwrap();
    let mut other = snapshot.clone();
    other.session_id = other_id.clone();
    other.root_session_id = other_id.clone();
    store
        .create_owned_snapshot(&other, "other-owner", "workflow")
        .unwrap();
    let other_publication = ManagerPublication {
        owner: "other-owner",
        workflow_id: "workflow",
        expected: &other,
        operation: "send",
        manager_session_id: Some("manager-1"),
        idempotency_key: Some("key"),
        request: &request,
        message: &message,
    };
    store.publish_manager_message(&other_publication).unwrap();
    assert_eq!(
        store.manager_session("manager-1", "other-owner").unwrap(),
        Some(other_id)
    );
    assert_eq!(
        store.manager_session("manager-1", "owner").unwrap(),
        Some(id.clone())
    );
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(
        reopened.manager_messages(&id, "owner").unwrap(),
        vec![message.clone()]
    );
    assert_eq!(
        reopened.load_snapshot(&id).unwrap().messages,
        vec![message.clone()]
    );
    assert!(matches!(
        reopened.manager_messages(&id, "foreign"),
        Err(StoreError::NotFound)
    ));
    let current = reopened.load_snapshot(&id).unwrap();
    let mut new_message = message.clone();
    new_message.communication_id = CommunicationId::new("replay-1").unwrap();
    new_message.created_order = 2;
    let replay = ManagerPublication {
        owner: "owner",
        workflow_id: "workflow",
        expected: &current,
        operation: "replay",
        manager_session_id: Some("manager-1"),
        idempotency_key: Some("replay-key"),
        request: &request,
        message: &new_message,
    };
    assert!(
        !reopened
            .requeue_manager_communication(&replay, "message-1", false)
            .unwrap()
            .replayed
    );
    assert!(
        reopened
            .requeue_manager_communication(&replay, "message-1", false)
            .unwrap()
            .replayed
    );
    reopened
        .record_manager_delivery_failure(&id, "owner", "message-1")
        .unwrap();
    let retry_snapshot = reopened.load_snapshot(&id).unwrap();
    let mut retry_message = message.clone();
    retry_message.communication_id = CommunicationId::new("retry-1").unwrap();
    retry_message.created_order = 3;
    let retry = ManagerPublication {
        expected: &retry_snapshot,
        operation: "retry",
        idempotency_key: Some("retry-key"),
        message: &retry_message,
        ..replay
    };
    assert!(
        !reopened
            .requeue_manager_communication(&retry, "message-1", true)
            .unwrap()
            .replayed
    );
    assert!(
        reopened
            .requeue_manager_communication(&retry, "message-1", true)
            .unwrap()
            .replayed
    );
    drop(reopened);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(reopened.load_snapshot(&id).unwrap().messages.len(), 3);
    let terminal_id = SessionId::new("terminal").unwrap();
    let mut terminal = snapshot.clone();
    terminal.session_id = terminal_id.clone();
    terminal.root_session_id = terminal_id.clone();
    terminal.status = SessionStatus::Completed;
    reopened
        .create_owned_snapshot(&terminal, "owner", "workflow")
        .unwrap();
    let terminal_publication = ManagerPublication {
        owner: "owner",
        workflow_id: "workflow",
        expected: &terminal,
        operation: "send",
        manager_session_id: Some("manager-1"),
        idempotency_key: Some("terminal-key"),
        request: &request,
        message: &message,
    };
    assert!(matches!(
        reopened.publish_manager_message(&terminal_publication),
        Err(StoreError::TerminalSnapshotConflict)
    ));
    assert!(
        reopened
            .manager_messages(&terminal_id, "owner")
            .unwrap()
            .is_empty()
    );
    assert!(
        reopened
            .load_snapshot(&terminal_id)
            .unwrap()
            .messages
            .is_empty()
    );

    let mut terminal_with_source = terminal.clone();
    terminal_with_source.session_id = SessionId::new("terminal-with-source").unwrap();
    terminal_with_source.root_session_id = terminal_with_source.session_id.clone();
    terminal_with_source.messages.push(message.clone());
    reopened
        .create_owned_snapshot(&terminal_with_source, "owner", "workflow")
        .unwrap();
    reopened
        .record_manager_delivery_failure(&terminal_with_source.session_id, "owner", "message-1")
        .unwrap();
    for (operation, failed) in [("replay", false), ("retry", true)] {
        let terminal_requeue = ManagerPublication {
            expected: &terminal_with_source,
            operation,
            manager_session_id: None,
            message: &new_message,
            ..terminal_publication
        };
        assert!(matches!(
            reopened.requeue_manager_communication(&terminal_requeue, "message-1", failed),
            Err(StoreError::TerminalSnapshotConflict)
        ));
        assert_eq!(
            reopened
                .load_snapshot(&terminal_with_source.session_id)
                .unwrap(),
            terminal_with_source
        );
        assert!(
            reopened
                .manager_messages(&terminal_with_source.session_id, "owner")
                .unwrap()
                .is_empty()
        );
    }
    let db = schema::open(&path).unwrap();
    let failure_count: i64 = db.connection().query_row(
        "SELECT count(*) FROM manager_delivery_failures WHERE session_id=?1 AND communication_id='message-1'",
        params![terminal_with_source.session_id.as_str()], |row| row.get(0),
    ).unwrap();
    assert_eq!(failure_count, 1);
}

#[test]
fn monitor_message_waits_for_attempt_settlement() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let id = SessionId::new("monitor-queue").unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let mut snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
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
    store
        .create_owned_snapshot(&snapshot, "owner", "workflow")
        .unwrap();
    let epoch = store.acquire_monitor(&id).unwrap().unwrap().epoch;
    let attempt = ExecutionId::new("active-attempt").unwrap();
    store.reserve_attempt_proof(&id, "owner", &attempt).unwrap();
    let message = WorkflowMessage {
        communication_id: CommunicationId::new("queued-message").unwrap(),
        from_step_id: StepId::new("from").unwrap(),
        to_step_id: StepId::new("to").unwrap(),
        source_step_execution_id: attempt.clone(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: json!({"text": "recover"}),
        created_order: 1,
        created_at: time,
        transition_condition: None,
    };
    let publication = ManagerPublication {
        owner: "owner",
        workflow_id: "workflow",
        expected: &snapshot,
        operation: "send",
        manager_session_id: None,
        idempotency_key: None,
        request: &message.payload,
        message: &message,
    };
    store.publish_monitor_message(&publication, epoch).unwrap();
    assert!(store.load_snapshot(&id).unwrap().messages.is_empty());
    assert!(matches!(
        store.merge_monitor_queue(&mut snapshot, "owner"),
        Err(StoreError::InvocationConflict)
    ));
    store.settle_attempt_proof(&id, "owner", &attempt).unwrap();
    store.merge_monitor_queue(&mut snapshot, "owner").unwrap();
    assert_eq!(snapshot.messages, vec![message]);
    assert_eq!(
        store.load_snapshot(&id).unwrap().messages,
        snapshot.messages
    );
    store.merge_monitor_queue(&mut snapshot, "owner").unwrap();
    assert_eq!(snapshot.messages.len(), 1);
}
