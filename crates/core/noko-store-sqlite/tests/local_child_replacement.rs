#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, InvocationKey, NestedInvocationKind,
    NestedReservation, SessionId, SessionSnapshot, SessionStatus, StepExecution,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;
fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}
fn snap(id: &str, parent: Option<&str>, status: SessionStatus) -> SessionSnapshot {
    let time = Utc.timestamp_opt(1, 0).unwrap();
    SessionSnapshot {
        session_id: SessionId::new(id).unwrap(),
        root_session_id: SessionId::new("parent").unwrap(),
        parent_session_id: parent.map(|p| SessionId::new(p).unwrap()),
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status,
        failure_kind: (status == SessionStatus::Failed).then_some(FailureKind::AdapterFailure),
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

#[test]
fn settled_child_replacement_is_generation_fenced_after_reopen() {
    use noko_session::{ClaimedSessionStore, LocalFanoutBranch, LocalFanoutWave};
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let base = snap("parent", None, SessionStatus::Created);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "first").unwrap();
    let mut active = base.clone();
    active.status = SessionStatus::Running;
    active.current_step_id = Some(StepId::new("source").unwrap());
    let t = active.created_at;
    let execution_id = ExecutionId::new("exec").unwrap();
    active.executions.push(StepExecution {
        execution_id: execution_id.clone(),
        step_id: StepId::new("source").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: t,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    attempt_proof::transfer(&store, &base, &active, "owner", "first", &execution_id).unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({}));
    staged.executions[0].set_pending_route_publication(json!({"next":"join"}));
    attempt_proof::settle_claimed(&store, &active, &staged, "owner", "first", &execution_id)
        .unwrap();
    let active = staged;
    let branch_id = "5:groupa".to_owned();
    let key = InvocationKey::derive(&base.session_id, &execution_id, &branch_id);
    let reservation = NestedReservation {
        key: key.clone(),
        parent_session_id: base.session_id.clone(),
        source_step_execution_id: execution_id.clone(),
        branch_id,
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new(format!("fanout-{}", key.0)).unwrap(),
        metadata: json!({"groupId":"group","index":0}),
    };
    let wave = LocalFanoutWave {
        execution: execution_id,
        group: "group".into(),
        join: StepId::new("join").unwrap(),
        entry: StepId::new("branch").unwrap(),
        input: json!({}),
        context: None,
        failure_policy: None,
        concurrency: 1,
        branches: vec![LocalFanoutBranch {
            index: 0,
            item: json!("arbitrary"),
            reservation: reservation.clone(),
        }],
    };
    let parent = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "first").unwrap();
    parent.pin_local_fanout(&active, &wave).unwrap();
    let mut initial = snap(
        reservation.child_session_id.as_str(),
        Some("parent"),
        SessionStatus::Created,
    );
    initial.current_step_id = Some(wave.entry.clone());
    parent
        .admit_local_fanout_child(&active, &wave, &key, &initial, "child-first")
        .unwrap();
    let child = parent
        .bind_local_fanout_child(&active, &wave, &key, &initial, "child-first")
        .unwrap();
    let old_id = ExecutionId::new("old").unwrap();
    let mut running = initial.clone();
    running.status = SessionStatus::Running;
    let mut old = active.executions[0].clone();
    old.execution_id = old_id.clone();
    old.step_id = wave.entry.clone();
    old.accepted_output = None;
    old.metadata = json!({});
    running.executions.push(old);
    child.transfer_claimed(&initial, &running, &old_id).unwrap();
    assert!(
        parent
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-second")
            .is_err()
    );
    let mut settled = running.clone();
    settled.executions[0].status = ExecutionStatus::Failed;
    settled.executions[0].failure_kind = Some(FailureKind::Stalled);
    settled.executions[0].failure_reason = Some("stall_recovery:rerun:restart=1".into());
    settled.executions[0].completed_at = Some(t);
    child
        .settle_claimed(&running, &settled, &old_id, false)
        .unwrap();
    drop(child);
    drop(parent);
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &base.session_id))
        .unwrap();
    drop(store);
    let store = open(&root);
    attempt_proof::claim(
        &store,
        &active,
        "owner",
        "workflow",
        Some(&json!({})),
        "second",
    )
    .unwrap();
    let parent = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "second").unwrap();
    assert_eq!(
        parent
            .recover_local_fanout(&active, &wave.execution, &wave.group)
            .unwrap(),
        wave
    );
    assert_eq!(
        parent
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-second")
            .unwrap(),
        settled
    );
    let child = parent
        .bind_local_fanout_child(&active, &wave, &key, &settled, "child-second")
        .unwrap();
    let new_id = ExecutionId::new("new").unwrap();
    let mut replacement = settled.clone();
    let mut next = running.executions[0].clone();
    next.execution_id = new_id.clone();
    next.input_snapshot =
        json!({"stallRecovery":{"action":"rerun","restartIndex":1,"previousExecutionId":"old"}});
    replacement.executions.push(next);
    child
        .transfer_claimed(&settled, &replacement, &new_id)
        .unwrap();
    assert!(
        attempt_proof::settle_claimed(&store, &running, &settled, "owner", "child-first", &old_id)
            .is_err()
    );
    let mut completed = replacement.clone();
    completed.executions[1].status = ExecutionStatus::Completed;
    completed.executions[1].completed_at = Some(t);
    child
        .settle_claimed(&replacement, &completed, &new_id, false)
        .unwrap();
    assert_eq!(completed.executions[1].step_id, wave.entry);
    assert_eq!(
        completed.executions[1].node_id,
        running.executions[0].node_id
    );
}
