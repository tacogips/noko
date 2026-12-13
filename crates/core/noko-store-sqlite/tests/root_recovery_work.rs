//! Run recovery never takes over a Work-owned session: a Work attempt ends only
//! through its own lease and report lifecycle.
use chrono::{TimeZone, Utc};
use noko_session::SessionStore as _;
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    StoreError,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

const OWNER: &str = "owner";
const GENERATION: &str = "generation";

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

fn created() -> SessionSnapshot {
    let time = Utc.timestamp_opt(1, 0).unwrap();
    let id = SessionId::new("root-1").unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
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

fn running(base: &SessionSnapshot) -> SessionSnapshot {
    let mut next = base.clone();
    next.status = SessionStatus::Running;
    next.current_step_id = Some(StepId::new("step").unwrap());
    next.executions.push(StepExecution {
        execution_id: ExecutionId::new("attempt-1").unwrap(),
        step_id: StepId::new("step").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: base.created_at,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    next
}

/// A claimed root run with one running step whose attempt proof is unsettled.
fn interrupted(store: &SqliteStore, admission: &Value) -> SessionSnapshot {
    let base = created();
    attempt_proof::create_claimed(store, &base, OWNER, "workflow", admission, GENERATION).unwrap();
    let active = running(&base);
    let execution = active.executions[0].execution_id.clone();
    attempt_proof::transfer(store, &base, &active, OWNER, GENERATION, &execution).unwrap();
    active
}

/// A claimed root run whose every attempt settled, so only its claim is stale.
fn idle(store: &SqliteStore, admission: &Value) -> SessionSnapshot {
    let base = created();
    attempt_proof::create_claimed(store, &base, OWNER, "workflow", admission, GENERATION).unwrap();
    base
}

fn live_claims(store: &SqliteStore, session: &SessionId) -> i64 {
    store
        .immediate_transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_session_claims WHERE session_id=?1 AND phase!='released'",
                    params![session.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap()
}

fn unsettled_proofs(store: &SqliteStore, session: &SessionId) -> i64 {
    store
        .immediate_transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0",
                    params![session.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap()
}

#[test]
fn settling_the_interrupted_step_of_a_work_owned_session_is_refused_without_fencing() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let admission = json!({"kind": "workAttempt"});
    let active = interrupted(&store, &admission);
    let execution = active.executions[0].execution_id.clone();
    let claims = live_claims(&store, &active.session_id);
    assert!(claims > 0);
    let refused = store.settle_interrupted_root_step(
        &active,
        OWNER,
        &execution,
        "operator acknowledged",
        Utc.timestamp_opt(2, 0).unwrap(),
    );
    assert!(matches!(refused, Err(StoreError::InvocationConflict)));
    assert_eq!(store.load(&active.session_id).unwrap(), active);
    assert_eq!(live_claims(&store, &active.session_id), claims);
    assert_eq!(unsettled_proofs(&store, &active.session_id), 1);
}

#[test]
fn reclaiming_a_work_owned_session_is_refused_without_fencing() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let admission = json!({"kind": "workAttempt"});
    let active = idle(&store, &admission);
    let claims = live_claims(&store, &active.session_id);
    let refused = store.claim_orphaned(&active, OWNER, "workflow", Some(&admission), "next");
    assert!(matches!(refused, Err(StoreError::InvocationConflict)));
    assert_eq!(store.load(&active.session_id).unwrap(), active);
    assert_eq!(live_claims(&store, &active.session_id), claims);
}

#[test]
fn a_run_owned_by_a_host_is_still_settled_and_reclaimed() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let admission = json!({"kind": "cli"});
    let active = interrupted(&store, &admission);
    let execution = active.executions[0].execution_id.clone();
    let settled = store
        .settle_interrupted_root_step(
            &active,
            OWNER,
            &execution,
            "operator acknowledged",
            Utc.timestamp_opt(2, 0).unwrap(),
        )
        .unwrap();
    assert_eq!(settled.executions[0].status, ExecutionStatus::Cancelled);
    assert_eq!(live_claims(&store, &active.session_id), 0);
}

#[test]
fn a_run_owned_by_a_host_is_reclaimed_where_a_work_run_is_refused() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let admission = json!({"kind": "cli"});
    let active = idle(&store, &admission);
    store
        .claim_orphaned(&active, OWNER, "workflow", Some(&admission), "next")
        .unwrap();
    assert_eq!(live_claims(&store, &active.session_id), 1);
}
