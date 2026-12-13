#![cfg(unix)]
//! Store defenses around an uncertain callee and the reclaim of a staged call.
use chrono::{TimeZone, Utc};
use noko_session::{
    ClaimedSessionStore, ExecutionId, ExecutionStatus, FailureKind, InvocationKey,
    LocalFanoutBranch, LocalFanoutWave, NestedInvocationKind, NestedReservation, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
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
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "gen").unwrap();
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

    fn failed_caller(&self) -> SessionSnapshot {
        let mut next = self.caller.clone();
        next.executions[0].status = ExecutionStatus::Completed;
        next.executions[0].completed_at = Some(next.created_at);
        next.executions[0].metadata = json!({});
        next.status = SessionStatus::Failed;
        next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
        next
    }

    fn fail(&self, next: &SessionSnapshot) -> bool {
        attempt_proof::ClaimedStore::bind(&self.store, &self.caller, "owner", "gen")
            .unwrap()
            .fail_unsettled_local_fanout(&self.caller, next, &self.wave, "reason", None)
            .is_ok()
    }
}

#[test]
fn a_callee_that_never_started_is_not_uncertain() {
    let call = call();
    assert!(!call.fail(&call.failed_caller()));
    assert_eq!(
        call.store.load(&call.caller.session_id).unwrap(),
        call.caller
    );
}

#[test]
fn failing_an_uncertain_callee_changes_only_the_call() {
    let call = call();
    let child = call.start_child();
    let good = call.failed_caller();

    let mut wrong_kind = good.clone();
    wrong_kind.failure_kind = Some(FailureKind::AdapterFailure);
    assert!(!call.fail(&wrong_kind));
    let mut other_state = good.clone();
    other_state.variables = json!({"changed": true});
    assert!(!call.fail(&other_state));
    let mut source_failed = good.clone();
    source_failed.executions[0].status = ExecutionStatus::Failed;
    assert!(!call.fail(&source_failed));
    let mut output_changed = good.clone();
    output_changed.executions[0].accepted_output = Some(json!({"changed": true}));
    assert!(!call.fail(&output_changed));
    assert_eq!(call.store.load(&child.session_id).unwrap(), child);

    assert!(call.fail(&good));
    let settled = call.store.load(&child.session_id).unwrap();
    assert_eq!(settled.status, SessionStatus::Failed);
    assert_eq!(settled.executions[0].status, ExecutionStatus::Failed);
    // The attempt of unknown effect keeps its unsettled proof.
    assert!(
        call.store
            .immediate_transaction(|tx| attempt_proof::require_settled(
                tx,
                &child.session_id,
                "owner"
            ))
            .is_err()
    );
}

/// A linked child that would otherwise qualify cannot be reclaimed on its own.
#[test]
fn a_linked_child_cannot_be_reclaimed_as_a_staged_call() {
    let call = call();
    let active = call.start_child();
    let execution = active.executions[0].execution_id.clone();
    let output = staged(&active);
    attempt_proof::settle_claimed(
        &call.store,
        &active,
        &output,
        "owner",
        "child-gen",
        &execution,
    )
    .unwrap();
    let loaded = call
        .store
        .load_owned_snapshot_with_admission(&output.session_id, "owner")
        .unwrap()
        .unwrap();
    assert!(
        call.store
            .reclaim_unpinned_local_call(
                &loaded.snapshot,
                "owner",
                &loaded.workflow_name,
                loaded.admission.as_ref(),
                "second",
                &execution,
            )
            .is_err()
    );
}

/// The running child pins its own one-branch wave and admits a leaf, then stops
/// before the leaf executes anything. Returns the leaf as admitted: `Created`
/// with a reserved claim.
fn admit_leaf(call: &Call) -> SessionSnapshot {
    let active = call.start_child();
    let execution = active.executions[0].execution_id.clone();
    let source = staged(&active);
    attempt_proof::settle_claimed(
        &call.store,
        &active,
        &source,
        "owner",
        "child-gen",
        &execution,
    )
    .unwrap();
    let mut wave = call.wave.clone();
    let reservation = &mut wave.branches[0].reservation;
    reservation.key = InvocationKey::derive(&source.session_id, &execution, &reservation.branch_id);
    reservation.parent_session_id = source.session_id.clone();
    reservation.source_step_execution_id = execution.clone();
    reservation.child_session_id = SessionId::new(format!("fanout-{}", reservation.key.0)).unwrap();
    let mut leaf = snap(
        reservation.child_session_id.as_str(),
        Some(source.session_id.as_str()),
    );
    let key = reservation.key.clone();
    leaf.current_step_id = Some(wave.entry.clone());
    wave.execution = execution;
    let child =
        attempt_proof::ClaimedStore::bind(&call.store, &source, "owner", "child-gen").unwrap();
    child.pin_local_fanout(&source, &wave).unwrap();
    child
        .admit_local_fanout_child(&source, &wave, &key, &leaf, "leaf-gen")
        .unwrap();
    leaf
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

fn assert_settled_and_fenced(store: &SqliteStore, session: &SessionId) {
    let settled = store.load(session).unwrap();
    assert_eq!(settled.status, SessionStatus::Failed);
    assert_eq!(
        settled.failure_kind,
        Some(FailureKind::FanoutDispatchFailed)
    );
    assert_eq!(live_claims(store, session), 0);
}

#[test]
fn settling_a_callee_tree_fences_a_created_leaf_with_a_reserved_claim() {
    let call = call();
    let leaf = admit_leaf(&call);
    assert_eq!(
        call.store.load(&leaf.session_id).unwrap().status,
        SessionStatus::Created
    );
    assert_eq!(live_claims(&call.store, &leaf.session_id), 1);

    assert!(call.fail(&call.failed_caller()));

    assert_settled_and_fenced(&call.store, &call.child.session_id);
    assert_settled_and_fenced(&call.store, &leaf.session_id);
}

#[test]
fn settling_a_callee_tree_fails_a_suspended_descendant() {
    let call = call();
    let leaf = admit_leaf(&call);
    let mut suspended = leaf.clone();
    suspended.status = SessionStatus::Suspended;
    call.store
        .immediate_transaction(|tx| {
            attempt_proof::release_claimed_in_transaction(
                tx, &leaf, &suspended, "owner", "leaf-gen",
            )
        })
        .unwrap();
    assert_eq!(call.store.load(&leaf.session_id).unwrap(), suspended);

    assert!(call.fail(&call.failed_caller()));

    assert_settled_and_fenced(&call.store, &call.child.session_id);
    assert_settled_and_fenced(&call.store, &leaf.session_id);
}

/// A Work lease that expired fails its run; the branch inside it, whose effect
/// is unknown, must end with it instead of staying running under a live claim.
#[test]
fn an_interrupted_branch_ends_with_a_run_whose_owner_was_lost() {
    let call = call();
    let active = call.start_child();
    assert_eq!(live_claims(&call.store, &call.child.session_id), 1);
    let mut failed = call.caller.clone();
    failed.status = SessionStatus::Failed;
    failed.failure_kind = Some(FailureKind::Unknown("leaseLost".into()));
    call.store
        .immediate_transaction(|tx| {
            noko_store_sqlite::attempt_proof::fence_claims_in(tx, &failed.session_id)?;
            noko_store_sqlite::end_descendants_after_owner_loss(
                tx,
                &failed.session_id,
                failed.created_at,
            )
        })
        .unwrap();
    let child = call.store.load(&call.child.session_id).unwrap();
    assert_eq!(child.status, SessionStatus::Cancelled);
    assert_eq!(child.executions[0].status, ExecutionStatus::Cancelled);
    assert_eq!(
        child.executions[0].execution_id,
        active.executions[0].execution_id
    );
    assert_eq!(live_claims(&call.store, &call.child.session_id), 0);
    assert_eq!(live_claims(&call.store, &failed.session_id), 0);
}
