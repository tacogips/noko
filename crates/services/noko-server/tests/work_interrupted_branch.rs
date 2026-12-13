#![cfg(unix)]
//! A branch interrupted inside a Work-owned run ends through the Work lease
//! lifecycle: the generic orphan cancellation refuses the run, and expiring its
//! lease fences the attempt, the run, its claims and the interrupted branch.
use chrono::{TimeZone, Utc};
use noko_session::{
    ClaimedSessionStore, ExecutionId, ExecutionStatus, InvocationKey, LocalFanoutBranch,
    LocalFanoutWave, NestedInvocationKind, NestedReservation, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, IntentId, TaskId},
    task::Task,
    workstore::{orphan, schema as work_schema},
};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

fn snap(id: &str, parent: Option<&str>) -> SessionSnapshot {
    let time = Utc.timestamp_opt(1, 0).unwrap();
    SessionSnapshot {
        session_id: SessionId::new(id).unwrap(),
        root_session_id: SessionId::new("parent").unwrap(),
        parent_session_id: parent.map(|p| SessionId::new(p).unwrap()),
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

fn running(base: &SessionSnapshot, step: &str, execution: &str) -> SessionSnapshot {
    let mut next = base.clone();
    next.status = SessionStatus::Running;
    next.current_step_id = Some(StepId::new(step).unwrap());
    next.executions.push(StepExecution {
        execution_id: ExecutionId::new(execution).unwrap(),
        step_id: StepId::new(step).unwrap(),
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

fn staged(active: &SessionSnapshot) -> SessionSnapshot {
    let mut next = active.clone();
    next.executions[0].accepted_output = Some(json!({}));
    next.executions[0].set_pending_route_publication(json!({"next":"join"}));
    next
}

/// A caller with a pinned one-branch wave and an admitted child.
struct Call {
    _root: TempDir,
    store: SqliteStore,
    caller: SessionSnapshot,
    wave: LocalFanoutWave,
    child: SessionSnapshot,
}

fn call() -> Call {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let base = snap("parent", None);
    attempt_proof::create_claimed(
        &store,
        &base,
        "owner",
        "workflow",
        &json!({"kind":"workAttempt"}),
        "gen",
    )
    .unwrap();
    let active = running(&base, "source", "exec");
    let execution = active.executions[0].execution_id.clone();
    attempt_proof::transfer(&store, &base, &active, "owner", "gen", &execution).unwrap();
    let caller = staged(&active);
    attempt_proof::settle_claimed(&store, &active, &caller, "owner", "gen", &execution).unwrap();
    let branch_id = "5:groupa".to_owned();
    let key = InvocationKey::derive(&base.session_id, &execution, &branch_id);
    let reservation = NestedReservation {
        key: key.clone(),
        parent_session_id: base.session_id.clone(),
        source_step_execution_id: execution.clone(),
        branch_id,
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new(format!("fanout-{}", key.0)).unwrap(),
        metadata: json!({"groupId":"group","index":0}),
    };
    let wave = LocalFanoutWave {
        execution,
        group: "group".into(),
        join: StepId::new("join").unwrap(),
        entry: StepId::new("branch").unwrap(),
        input: json!({}),
        context: None,
        failure_policy: None,
        concurrency: 1,
        branches: vec![LocalFanoutBranch {
            index: 0,
            item: json!("item"),
            reservation: reservation.clone(),
        }],
    };
    let parent = attempt_proof::ClaimedStore::bind(&store, &caller, "owner", "gen").unwrap();
    parent.pin_local_fanout(&caller, &wave).unwrap();
    let mut child = snap(reservation.child_session_id.as_str(), Some("parent"));
    child.current_step_id = Some(wave.entry.clone());
    parent
        .admit_local_fanout_child(&caller, &wave, &key, &child, "child-gen")
        .unwrap();
    drop(parent);
    Call {
        _root: root,
        store,
        caller,
        wave,
        child,
    }
}

impl Call {
    /// Enter the child's first node and return the running child.
    fn start_child(&self) -> SessionSnapshot {
        let parent =
            attempt_proof::ClaimedStore::bind(&self.store, &self.caller, "owner", "gen").unwrap();
        let key = &self.wave.branches[0].reservation.key;
        let child = parent
            .bind_local_fanout_child(&self.caller, &self.wave, key, &self.child, "child-gen")
            .unwrap();
        let active = running(&self.child, "branch", "inner");
        child
            .transfer_claimed(&self.child, &active, &active.executions[0].execution_id)
            .unwrap();
        active
    }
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

#[test]
fn an_interrupted_branch_in_a_work_run_ends_through_the_lease_lifecycle() {
    let call = call();
    let active = call.start_child();
    let root = call.caller.session_id.clone();
    let child_id = call.child.session_id.clone();
    let path = call._root.path().canonicalize().unwrap();
    let before = Utc.timestamp_opt(100, 0).unwrap();
    let expires = Utc.timestamp_opt(150, 0).unwrap();
    let now = Utc.timestamp_opt(200, 0).unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Running;
    task.fence = 3;
    let attempt = Attempt {
        id: AttemptId::new("attempt").unwrap(),
        task_id: task.id.clone(),
        generation: 1,
        session_id: root.as_str().into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Running,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::NodeStarted,
            token_digest: "".into(),
            reserved_at: before,
            authorized_at: Some(before),
            node_started_at: Some(before),
            updated_at: before,
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    let task_json = serde_json::to_string(&task).unwrap();
    let attempt_json = serde_json::to_string(&attempt).unwrap();
    call.store
        .immediate_transaction(|tx| {
            work_schema::initialize(tx, &path.join("runtime-message-log.sqlite")).unwrap();
            let conn = tx.connection();
            conn.execute("INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')", []).unwrap();
            conn.execute(
                "INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,3,'running',?1)",
                params![task_json.as_str()],
            ).unwrap();
            conn.execute(
                "INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,payload_json) VALUES (?1,'attempt','task','running','nodeStarted',?2)",
                params![root.as_str(), attempt_json.as_str()],
            ).unwrap();
            conn.execute(
                "INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES (?1,4,'active',?2)",
                params![root.as_str(), expires.to_rfc3339().as_str()],
            ).unwrap();
            Ok(())
        })
        .unwrap();
    assert_eq!(live_claims(&call.store, &child_id), 1);

    // The generic orphan cancellation refuses a Work-owned run.
    assert!(call.store.cancel_orphaned_run(&root, "owner", now).is_err());
    assert_eq!(
        call.store.load(&root).unwrap().status,
        SessionStatus::Running
    );
    assert_eq!(
        call.store.load(&child_id).unwrap().status,
        SessionStatus::Running
    );

    // The unexpired lease cannot be fenced; the expired one is.
    call.store
        .immediate_transaction(|tx| Ok(orphan::fence_orphan(tx, root.as_str(), expires).is_err()))
        .map(|early| assert!(early))
        .unwrap();
    let fence = call
        .store
        .immediate_transaction(|tx| Ok(orphan::fence_orphan(tx, root.as_str(), now).unwrap()))
        .unwrap();
    assert_eq!(fence, 5);

    // The run, the attempt, the lease and the interrupted branch all settle.
    let failed = call.store.load(&root).unwrap();
    assert_eq!(failed.status, SessionStatus::Failed);
    let child = call.store.load(&child_id).unwrap();
    assert_eq!(child.status, SessionStatus::Cancelled);
    assert_eq!(child.executions[0].status, ExecutionStatus::Cancelled);
    assert_eq!(
        child.executions[0].execution_id,
        active.executions[0].execution_id
    );
    assert_eq!(live_claims(&call.store, &child_id), 0);
    assert_eq!(live_claims(&call.store, &root), 0);
    let (attempt_state, lease_state, task_fence): (String, String, i64) = call
        .store
        .immediate_transaction(|tx| {
            let conn = tx.connection();
            let attempt: String = conn
                .query_row(
                    "SELECT state FROM work_attempts WHERE session_id=?1",
                    params![root.as_str()],
                    |row| row.get(0),
                )
                .unwrap();
            let lease: String = conn
                .query_row(
                    "SELECT state FROM work_leases WHERE session_id=?1",
                    params![root.as_str()],
                    |row| row.get(0),
                )
                .unwrap();
            let fence: i64 = conn
                .query_row("SELECT fence FROM work_tasks WHERE id='task'", [], |row| {
                    row.get(0)
                })
                .unwrap();
            Ok((attempt, lease, fence))
        })
        .unwrap();
    assert_eq!(attempt_state, "terminal");
    assert_eq!(lease_state, "fenced");
    assert_eq!(task_fence, 5);
}
