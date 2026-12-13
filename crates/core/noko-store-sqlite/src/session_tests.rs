use crate::{auxiliary, definition_history, inbound_receipts, journal, payload, session, tx::Tx};
use chrono::Utc;
use noko_session::{
    model::{
        ExecutionId, InvocationKey, NestedInvocationKind, NestedInvocationPhase, NestedReservation,
        SessionId, SessionSnapshot, SessionStatus,
    },
    store::{RuntimeTx, StoreError},
};
use noko_sqlitex::turso::params;
use noko_workflow::model::WorkflowId;

pub(crate) fn setup() -> crate::test_db::TestDb {
    let conn = crate::test_db::TestDb::open_in_memory().unwrap();
    for schema in [
        session::SCHEMA,
        journal::SCHEMA,
        definition_history::SCHEMA,
        auxiliary::SCHEMA,
        inbound_receipts::SCHEMA,
    ] {
        conn.execute_batch(schema).unwrap();
    }
    inbound_receipts::migrate(&conn).unwrap();
    crate::loop_baseline::migrate(&conn).unwrap();
    conn
}
pub(crate) fn snapshot() -> SessionSnapshot {
    let id = SessionId::new("s1").unwrap();
    let now = Utc::now();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("wf").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    }
}
#[test]
fn snapshot_rollback_terminal_guard_and_identity_projection() {
    let mut conn = setup();
    let tx = conn.transaction().unwrap();
    let mut view = Tx::new(&tx);
    let mut snap = snapshot();
    view.save_snapshot_tx(&snap).unwrap();
    assert_eq!(view.load_snapshot_tx(&snap.session_id).unwrap(), snap);
    assert!(
        auxiliary::startup_identity(&view, &snap.session_id)
            .unwrap()
            .is_some()
    );
    view.connection()
        .execute(
            "INSERT INTO work_attempts VALUES (?1)",
            params![snap.session_id.as_str()],
        )
        .unwrap();
    snap.status = SessionStatus::Completed;
    view.save_snapshot_tx(&snap).unwrap();
    snap.status = SessionStatus::Running;
    assert!(matches!(
        view.save_snapshot_tx(&snap),
        Err(StoreError::TerminalSnapshotConflict)
    ));
    drop(tx);
    let count: i64 = conn
        .query_row("SELECT count(*) FROM workflow_runtime_snapshots", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(count, 0);
}
#[test]
fn journal_and_recursive_payload_release() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let parent = SessionId::new("parent").unwrap();
    let exec = ExecutionId::new("exec").unwrap();
    let key = InvocationKey::derive(&parent, &exec, "branch");
    let mut req = NestedReservation {
        key: key.clone(),
        parent_session_id: parent.clone(),
        source_step_execution_id: exec,
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: serde_json::json!({}),
    };
    assert_eq!(
        journal::reserve(&tx, &req).unwrap(),
        journal::reserve(&tx, &req).unwrap()
    );
    req.child_session_id = SessionId::new("other").unwrap();
    assert!(matches!(
        journal::reserve(&tx, &req),
        Err(StoreError::InvocationConflict)
    ));
    journal::attach(&tx, &key, &parent, "callee", b"data").unwrap();
    assert_eq!(journal::hydrate(&tx, &key, "callee").unwrap(), b"data");
    tx.connection()
        .execute(
            "UPDATE workflow_runtime_payloads SET payload=?1",
            params![b"bad".as_slice()],
        )
        .unwrap();
    assert!(matches!(
        journal::hydrate(&tx, &key, "callee"),
        Err(StoreError::DigestMismatch)
    ));
    journal::require_recovery(&tx, &key).unwrap();
    assert!(journal::ensure_child_allowed(&tx, &key).is_err());
    assert!(journal::advance(&tx, &key, NestedInvocationPhase::Delivered).is_err());
    tx.connection().execute("INSERT INTO workflow_runtime_payloads VALUES (?1,'orphan1',X'01'),(?1,'orphan2',X'02')",params![parent.as_str()]).unwrap();
    tx.connection()
        .execute(
            "INSERT INTO workflow_runtime_payload_refs VALUES (?1,'orphan1','orphan2')",
            params![parent.as_str()],
        )
        .unwrap();
    assert_eq!(payload::release_unreferenced_payloads(&tx).unwrap(), 2);
    assert!(auxiliary::summary_limit(0).is_err());
    assert!(auxiliary::summary_limit(200).is_ok());
    assert!(auxiliary::message_limit(500).is_ok());
    assert!(auxiliary::message_limit(501).is_err());
}

#[test]
fn cancellation_requires_explicit_settlement_and_deletion_preserves_external_payloads() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let mut tx = Tx::new(&dbtx);
    let mut snap = snapshot();
    tx.save_snapshot_tx(&snap).unwrap();
    tx.connection()
        .execute(
            "INSERT INTO work_attempts VALUES(?1)",
            params![snap.session_id.as_str()],
        )
        .unwrap();
    tx.connection()
        .execute(
            "INSERT INTO work_cancellations VALUES(?1,1,0)",
            params![snap.session_id.as_str()],
        )
        .unwrap();
    snap.status = SessionStatus::Cancelled;
    assert!(matches!(
        tx.save_snapshot_tx(&snap),
        Err(StoreError::CancellationPending)
    ));
    session::save_with_cancellation_settlement(&tx, &snap, true).unwrap();
    tx.connection()
        .execute(
            "INSERT INTO workflow_runtime_payloads VALUES('external','orphan',X'01')",
            [],
        )
        .unwrap();
    assert_eq!(tx.delete_family_tx(&[snap.session_id.clone()]).unwrap(), 1);
    let remains: i64 = tx
        .connection()
        .query_row(
            "SELECT count(*) FROM workflow_runtime_payloads WHERE root_session_id='external'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(remains, 1);
}

pub(crate) fn execution(id: &str) -> noko_session::model::StepExecution {
    use noko_session::model::ExecutionStatus;
    use noko_workflow::model::ids::{NodeId, StepId};
    noko_session::model::StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new("step").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Completed,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: serde_json::json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: Utc::now(),
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: serde_json::json!({}),
    }
}
#[test]
fn execution_append_and_changed_prefix_safe_save() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let mut tx = Tx::new(&dbtx);
    let mut snap = snapshot();
    snap.executions.push(execution("a"));
    tx.save_snapshot_tx(&snap).unwrap();
    let first: String = tx
        .connection()
        .query_row(
            "SELECT payload_sha256 FROM workflow_runtime_executions WHERE ordinal=0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    snap.executions.push(execution("b"));
    tx.save_snapshot_tx(&snap).unwrap();
    let after: String = tx
        .connection()
        .query_row(
            "SELECT payload_sha256 FROM workflow_runtime_executions WHERE ordinal=0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(first, after);
    snap.executions[0].metadata = serde_json::json!({"changed":true});
    tx.save_snapshot_tx(&snap).unwrap();
    let changed: String = tx
        .connection()
        .query_row(
            "SELECT payload_sha256 FROM workflow_runtime_executions WHERE ordinal=0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_ne!(first, changed);
    assert_eq!(tx.load_snapshot_tx(&snap.session_id).unwrap(), snap);
}
#[test]
fn journal_delivery_once_and_family_vetoes() {
    use noko_session::model::{
        CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
    };
    use noko_workflow::model::ids::StepId;
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let mut tx = Tx::new(&dbtx);
    let mut parent = snapshot();
    let exec = ExecutionId::new("exec").unwrap();
    let key = InvocationKey::derive(&parent.session_id, &exec, "branch");
    parent.status = SessionStatus::Running;
    tx.save_snapshot_tx(&parent).unwrap();
    assert!(matches!(
        tx.delete_family_tx(&[parent.session_id.clone()]),
        Err(StoreError::FamilyDeletionBlocked { .. })
    ));
    parent.status = SessionStatus::Created;
    tx.save_snapshot_tx(&parent).unwrap();
    let req = NestedReservation {
        key: key.clone(),
        parent_session_id: parent.session_id.clone(),
        source_step_execution_id: exec.clone(),
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: serde_json::json!({}),
    };
    journal::reserve(&tx, &req).unwrap();
    assert!(matches!(
        tx.delete_family_tx(&[parent.session_id.clone()]),
        Err(StoreError::FamilyDeletionBlocked { .. })
    ));
    let msg = WorkflowMessage {
        communication_id: CommunicationId::new(journal::communication_id(&key).unwrap()).unwrap(),
        from_step_id: StepId::new("a").unwrap(),
        to_step_id: StepId::new("b").unwrap(),
        source_step_execution_id: exec,
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Fanout,
        payload: serde_json::json!({}),
        created_order: 1,
        created_at: Utc::now(),
        transition_condition: None,
    };
    assert!(journal::deliver(&tx, &key, &msg).unwrap());
    assert!(!journal::deliver(&tx, &key, &msg).unwrap());
    let mut different = msg.clone();
    different.payload = serde_json::json!({"different":true});
    assert!(journal::deliver(&tx, &key, &different).is_err());
    assert!(journal::require_recovery(&tx, &key).is_err());
    assert_eq!(
        tx.load_snapshot_tx(&parent.session_id)
            .unwrap()
            .messages
            .len(),
        1
    );
}

#[test]
fn pinned_family_is_not_deleted() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let mut tx = Tx::new(&dbtx);
    let snap = snapshot();
    tx.save_snapshot_tx(&snap).unwrap();
    tx.connection()
        .execute(
            "INSERT INTO definition_pins(session_id,version_id) VALUES (?1,1)",
            params![snap.session_id.as_str()],
        )
        .unwrap();
    assert!(matches!(
        tx.delete_family_tx(std::slice::from_ref(&snap.session_id)),
        Err(StoreError::FamilyDeletionBlocked { .. })
    ));
    assert_eq!(tx.load_snapshot_tx(&snap.session_id).unwrap(), snap);
}

#[test]
fn corrupted_session_is_never_silently_overwritten() {
    let mut conn = setup();
    let dbtx = conn.transaction().unwrap();
    let tx = Tx::new(&dbtx);
    let mut snap = snapshot();
    session::save(&tx, &snap).unwrap();
    tx.connection()
        .execute(
            "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$._rielaExecutionWitness','bad')",
            [],
        )
        .unwrap();
    let header = |tx: &Tx<'_>| -> String {
        tx.connection()
            .query_row(
                "SELECT header_json FROM workflow_runtime_snapshots",
                [],
                |row| row.get(0),
            )
            .unwrap()
    };
    let corrupted = header(&tx);
    snap.status = SessionStatus::Running;
    assert!(matches!(
        session::save(&tx, &snap),
        Err(StoreError::DigestMismatch)
    ));
    assert_eq!(header(&tx), corrupted);
}
