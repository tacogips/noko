#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, InvocationKey, NestedInvocationKind,
    NestedInvocationStore, NestedReservation, SessionId, SessionSnapshot, SessionStatus,
    SessionStore, StepExecution, StoreError,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{
    SqliteStore, attempt_proof,
    fanout::{
        FanoutJoinBranch, FanoutJoinKey, FanoutJoinWave, FanoutTerminalReceipt,
        FanoutTerminalStatus,
    },
    schema,
};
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
fn fixture(store: &SqliteStore, count: usize) -> (FanoutJoinWave, Vec<NestedReservation>) {
    let mut parent = snap("parent", None, SessionStatus::Running);
    let t = parent.created_at;
    parent.executions.push(StepExecution {
        execution_id: ExecutionId::new("exec").unwrap(),
        step_id: StepId::new("source").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Completed,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: t,
        completed_at: Some(t),
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    store.save(&parent).unwrap();
    let key = FanoutJoinKey {
        workflow_id: parent.workflow_id.clone(),
        parent_session_id: parent.session_id.clone(),
        source_execution_id: ExecutionId::new("exec").unwrap(),
        group_id: "group".into(),
    };
    let mut branches = Vec::new();
    let mut reservations = Vec::new();
    let mut digests = Vec::new();
    for i in 0..count {
        let name = format!("branch-{i}");
        let item = json!([{"id":name}]);
        let r = NestedReservation {
            key: InvocationKey::derive(&parent.session_id, &key.source_execution_id, &name),
            parent_session_id: parent.session_id.clone(),
            source_step_execution_id: key.source_execution_id.clone(),
            branch_id: name.clone(),
            kind: NestedInvocationKind::Fanout,
            child_session_id: SessionId::new(format!("child-{i}")).unwrap(),
            metadata: json!({"groupId":"group"}),
        };
        digests.push(sha256_hex(&canonical_json(&item).unwrap()));
        branches.push(FanoutJoinBranch {
            invocation_key: r.key.clone(),
            item,
        });
        reservations.push(r);
    }
    (
        FanoutJoinWave {
            join_step_id: Some(StepId::new("join").unwrap()),
            shared_workspace: false,
            key,
            branches,
            context: json!({"version":1,"identityKey":"id","context":null,"batchDigests":digests}),
        },
        reservations,
    )
}
fn terminal(store: &SqliteStore, r: &NestedReservation, failed: bool) {
    store.reserve(r).unwrap();
    let mut child = snap(
        r.child_session_id.as_str(),
        Some("parent"),
        if failed {
            SessionStatus::Failed
        } else {
            SessionStatus::Completed
        },
    );
    if !failed {
        let parent = SessionStore::load(store, &SessionId::new("parent").unwrap()).unwrap();
        let mut execution = parent.executions[0].clone();
        execution.status = ExecutionStatus::Completed;
        execution.completed_at = Some(child.created_at);
        execution.accepted_output = Some(json!({"ok":true}));
        child.executions.push(execution);
    }
    store.save(&child).unwrap();
    let receipt = FanoutTerminalReceipt {
        status: if failed {
            FanoutTerminalStatus::Failed
        } else {
            FanoutTerminalStatus::Completed
        },
        output: (!failed).then(|| json!({"ok":true})),
    };
    store
        .record_child_terminal(
            &r.key,
            &SessionId::new("parent").unwrap(),
            &serde_json::to_vec(&receipt).unwrap(),
        )
        .unwrap();
}
#[test]
fn partial_reopen_and_idempotent_publication() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let (wave, reservations) = fixture(&store, 2);
    store.prepare_fanout_join(&wave).unwrap();
    terminal(&store, &reservations[0], false);
    assert!(matches!(
        store.publish_fanout_join(&wave.key),
        Err(StoreError::InvocationConflict)
    ));
    terminal(&store, &reservations[1], true);
    let join = store.publish_fanout_join(&wave.key).unwrap();
    assert_eq!(join["allBranchesCompleted"], false);
    assert_eq!(join["branches"][0]["index"], 0);
    assert_eq!(join["branches"][1]["status"], "failed");
    assert_eq!(store.publish_fanout_join(&wave.key).unwrap(), join);
    drop(store);
    let store = open(&root);
    assert_eq!(
        store.read_fanout_join(&wave.key).unwrap(),
        Some(join.clone())
    );
    assert_eq!(store.publish_fanout_join(&wave.key).unwrap(), join);
    let count: i64 = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM workflow_fanout_joins", [], |r| {
                    r.get(0)
                })
                .unwrap())
        })
        .unwrap();
    assert_eq!(count, 1);
}
#[test]
fn empty_and_ambiguous_waves_fail_closed() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let (wave, _) = fixture(&store, 0);
    store.prepare_fanout_join(&wave).unwrap();
    assert_eq!(
        store.publish_fanout_join(&wave.key).unwrap()["branches"],
        json!([])
    );
    let mut altered = wave.clone();
    altered.context["context"] = json!("changed");
    assert!(matches!(
        store.prepare_fanout_join(&altered),
        Err(StoreError::InvocationConflict)
    ));
    let mut wrong = wave.key.clone();
    wrong.workflow_id = WorkflowId::new("other").unwrap();
    assert!(store.read_fanout_join(&wrong).unwrap().is_none());
    let (mut other, _) = fixture(&store, 2);
    other.branches[1] = other.branches[0].clone();
    assert!(matches!(
        store.prepare_fanout_join(&other),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn empty_shared_wave_preserves_ownership_annotation_after_reopen() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let (mut wave, _) = fixture(&store, 0);
    wave.shared_workspace = true;
    store.prepare_fanout_join(&wave).unwrap();
    drop(store);
    let store = open(&root);
    let join = store.publish_fanout_join(&wave.key).unwrap();
    assert_eq!(
        join["writeOwnership"],
        json!({"mode": "shared-workspace", "isolated": false})
    );
    assert_eq!(store.read_fanout_join(&wave.key).unwrap(), Some(join));
}

#[test]
fn claimed_settlement_is_atomic_across_reopen_and_rejects_stale_replay() {
    let fixture_root = tempfile::tempdir().unwrap();
    let fixture_store = open(&fixture_root);
    let (wave, reservations) = fixture(&fixture_store, 2);
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let base = snap("parent", None, SessionStatus::Created);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    let mut active = base.clone();
    active.status = SessionStatus::Running;
    active.current_step_id = Some(StepId::new("source").unwrap());
    let mut execution = SessionStore::load(&fixture_store, &base.session_id)
        .unwrap()
        .executions
        .remove(0);
    execution.status = ExecutionStatus::Running;
    execution.completed_at = None;
    active.executions.push(execution);
    attempt_proof::transfer(
        &store,
        &base,
        &active,
        "owner",
        "generation",
        &wave.key.source_execution_id,
    )
    .unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({"batch": true}));
    staged.executions[0].set_pending_route_publication(json!({"next": "join"}));
    attempt_proof::settle_claimed(
        &store,
        &active,
        &staged,
        "owner",
        "generation",
        &wave.key.source_execution_id,
    )
    .unwrap();
    let active = staged;
    let mut legacy_wave = wave.clone();
    legacy_wave.join_step_id = None;
    assert!(
        store
            .prepare_claimed_fanout_join(&legacy_wave, &active, "owner", "generation")
            .is_err()
    );
    assert!(
        store
            .prepare_claimed_fanout_join(&wave, &active, "owner", "stale")
            .is_err()
    );
    store
        .prepare_claimed_fanout_join(&wave, &active, "owner", "generation")
        .unwrap();
    terminal(&store, &reservations[0], false);
    let mut next = active.clone();
    next.current_step_id = Some(StepId::new("join").unwrap());
    next.executions[0].status = ExecutionStatus::Completed;
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    assert!(
        store
            .settle_claimed_fanout_join(&wave.key, &active, &next, "owner", "generation")
            .is_err()
    );
    assert_eq!(
        SessionStore::load(&store, &base.session_id).unwrap(),
        active
    );
    assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
    drop(store);
    let store = open(&root);
    assert_eq!(
        SessionStore::load(&store, &base.session_id).unwrap(),
        active
    );
    assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
    terminal(&store, &reservations[1], true);
    for (owner, generation) in [("other", "generation"), ("owner", "stale")] {
        assert!(
            store
                .settle_claimed_fanout_join(&wave.key, &active, &next, owner, generation)
                .is_err()
        );
        assert_eq!(
            SessionStore::load(&store, &base.session_id).unwrap(),
            active
        );
        assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
    }
    let mut wrong_destination = next.clone();
    wrong_destination.current_step_id = Some(StepId::new("other").unwrap());
    assert!(
        store
            .settle_claimed_fanout_join(
                &wave.key,
                &active,
                &wrong_destination,
                "owner",
                "generation"
            )
            .is_err()
    );
    assert_eq!(
        SessionStore::load(&store, &base.session_id).unwrap(),
        active
    );
    assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
    let mut corrupt = next.clone();
    corrupt.variables = json!({"unexpected": true});
    assert!(
        store
            .settle_claimed_fanout_join(&wave.key, &active, &corrupt, "owner", "generation")
            .is_err()
    );
    assert_eq!(
        SessionStore::load(&store, &base.session_id).unwrap(),
        active
    );
    assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
    for (pending, handover) in [(1, 0), (0, 1)] {
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute(
                        "INSERT INTO work_cancellations VALUES (?1,?2,?3)",
                        noko_sqlitex::turso::params![base.session_id.as_str(), pending, handover],
                    )
                    .unwrap();
                Ok(())
            })
            .unwrap();
        assert!(matches!(
            store.settle_claimed_fanout_join(&wave.key, &active, &next, "owner", "generation"),
            Err(StoreError::CancellationPending)
        ));
        assert_eq!(
            SessionStore::load(&store, &base.session_id).unwrap(),
            active
        );
        assert_eq!(store.read_fanout_join(&wave.key).unwrap(), None);
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute(
                        "DELETE FROM work_cancellations WHERE session_id=?1",
                        params![base.session_id.as_str()],
                    )
                    .unwrap();
                Ok(())
            })
            .unwrap();
    }
    let join = store
        .settle_claimed_fanout_join(&wave.key, &active, &next, "owner", "generation")
        .unwrap();
    assert!(
        store
            .settle_claimed_fanout_join(&wave.key, &active, &next, "owner", "generation")
            .is_err()
    );
    drop(store);
    let store = open(&root);
    let delivered = SessionStore::load(&store, &base.session_id).unwrap();
    assert_eq!(delivered.messages.len(), 1);
    assert_eq!(
        delivered.messages[0].to_step_id,
        StepId::new("join").unwrap()
    );
    assert_eq!(delivered.messages[0].payload, json!({"fanoutJoin": join}));
    let mut without_message = delivered;
    without_message.messages.clear();
    assert_eq!(without_message, next);
    assert_eq!(
        store.read_fanout_join(&wave.key).unwrap(),
        Some(join.clone())
    );
    assert_eq!(store.publish_fanout_join(&wave.key).unwrap(), join);
}

#[test]
fn legacy_wave_without_destination_remains_readable() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let (mut wave, _) = fixture(&store, 0);
    wave.join_step_id = None;
    let serialized = serde_json::to_value(&wave).unwrap();
    assert!(serialized.get("joinStepId").is_none());
    assert_eq!(
        serde_json::from_value::<FanoutJoinWave>(serialized).unwrap(),
        wave
    );
    store.prepare_fanout_join(&wave).unwrap();
    drop(store);
    let store = open(&root);
    assert_eq!(
        store.publish_fanout_join(&wave.key).unwrap()["branches"],
        json!([])
    );
}

#[test]
fn local_fanout_claimed_journal_reopens_and_fences_generation() {
    use noko_session::{
        ClaimedSessionStore, LocalFanoutBranch, LocalFanoutReceipt, LocalFanoutStatus,
        LocalFanoutWave, NestedInvocationPhase,
    };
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
    // Reopening after the source settles but before its wave is pinned must
    // reactivate the replacement generation without dispatching the source again.
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &base.session_id))
        .unwrap();
    attempt_proof::claim(
        &store,
        &active,
        "owner",
        "workflow",
        Some(&json!({})),
        "first-reopened",
    )
    .unwrap();
    let claim =
        attempt_proof::ClaimedStore::bind(&store, &active, "owner", "first-reopened").unwrap();
    claim.pin_local_fanout(&active, &wave).unwrap();
    assert!(store.reserve(&reservation).is_err());
    let first = claim.reserve_local_fanout(&active, &wave, &key).unwrap();
    assert_eq!(
        claim.reserve_local_fanout(&active, &wave, &key).unwrap(),
        first
    );
    let mut mismatch = wave.clone();
    mismatch.branches[0].item = json!("different");
    assert!(
        claim
            .reserve_local_fanout(&active, &mismatch, &key)
            .is_err()
    );
    drop(claim);
    drop(store);
    let store = open(&root);
    let stale =
        attempt_proof::ClaimedStore::bind(&store, &active, "owner", "first-reopened").unwrap();
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &base.session_id))
        .unwrap();
    assert!(stale.reserve_local_fanout(&active, &wave, &key).is_err());
    drop(stale);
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
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "second").unwrap();
    let mut wrong_wave = wave.clone();
    wrong_wave.entry = StepId::new("other").unwrap();
    assert!(claim.resume_local_fanout(&active, &wrong_wave).is_err());
    assert!(
        claim
            .recover_local_fanout(&active, &wave.execution, "wrong")
            .is_err()
    );
    assert_eq!(
        claim
            .recover_local_fanout(&active, &wave.execution, &wave.group)
            .unwrap(),
        wave
    );
    claim.pin_local_fanout(&active, &wave).unwrap();
    assert_eq!(
        claim
            .load_local_fanout(&active, &wave.execution, &wave.group)
            .unwrap(),
        wave
    );
    assert_eq!(
        claim.reserve_local_fanout(&active, &wave, &key).unwrap(),
        first
    );
    let mut initial = snap(
        reservation.child_session_id.as_str(),
        Some("parent"),
        SessionStatus::Created,
    );
    initial.current_step_id = Some(StepId::new("branch").unwrap());
    assert_eq!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-first")
            .unwrap(),
        initial
    );
    assert!(
        claim
            .bind_local_fanout_child(&active, &wave, &key, &initial, "child-first")
            .is_ok()
    );
    assert!(
        claim
            .bind_local_fanout_child(&active, &wave, &key, &initial, "wrong-generation")
            .is_err()
    );
    assert!(
        claim
            .bind_local_fanout_child(&active, &mismatch, &key, &initial, "child-first")
            .is_err()
    );
    assert_eq!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-first")
            .unwrap(),
        initial
    );
    let mut different_initial = initial.clone();
    different_initial.current_step_id = Some(StepId::new("other").unwrap());
    assert!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &different_initial, "child-first")
            .is_err()
    );
    let child_claim =
        attempt_proof::ClaimedStore::bind(&store, &initial, "owner", "child-first").unwrap();
    let mut progress = initial.clone();
    progress.updated_at += chrono::Duration::seconds(1);
    child_claim.save_claimed(&initial, &progress).unwrap();
    let completed_id = ExecutionId::new("child-completed").unwrap();
    let mut running_child = progress.clone();
    running_child.status = SessionStatus::Running;
    let mut completed_execution = active.executions[0].clone();
    completed_execution.execution_id = completed_id.clone();
    completed_execution.step_id = wave.entry.clone();
    completed_execution.accepted_output = None;
    completed_execution.metadata = json!({});
    running_child.executions.push(completed_execution);
    child_claim
        .transfer_claimed(&progress, &running_child, &completed_id)
        .unwrap();
    let mut staged_child = running_child.clone();
    staged_child.executions[0].accepted_output = Some(json!({"durable":"progress"}));
    staged_child.executions[0].set_pending_route_publication(json!({}));
    child_claim
        .settle_claimed(&running_child, &staged_child, &completed_id, false)
        .unwrap();
    let mut completed_child = staged_child.clone();
    completed_child.executions[0].status = ExecutionStatus::Completed;
    completed_child.executions[0].completed_at = Some(completed_child.updated_at);
    child_claim
        .publish_claimed(&staged_child, &completed_child, &completed_id, false, None)
        .unwrap();
    let progress = completed_child;
    assert!(store.save(&progress).is_err());
    assert!(
        store
            .immediate_transaction(|tx| noko_store_sqlite::session::save(tx, &progress))
            .is_err()
    );
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &base.session_id))
        .unwrap();
    assert!(child_claim.save_claimed(&progress, &progress).is_err());
    let stale_id = ExecutionId::new("stale").unwrap();
    let mut running = progress.clone();
    running.status = SessionStatus::Running;
    let mut stale_execution = active.executions[0].clone();
    stale_execution.execution_id = stale_id.clone();
    stale_execution.step_id = wave.entry.clone();
    stale_execution.accepted_output = None;
    running.executions.push(stale_execution);
    assert!(
        child_claim
            .transfer_claimed(&progress, &running, &stale_id)
            .is_err()
    );
    drop(child_claim);
    drop(claim);
    drop(store);
    let store = open(&root);
    assert!(attempt_proof::ClaimedStore::bind(&store, &progress, "owner", "child-first").is_err());
    assert!(
        attempt_proof::save_claimed(&store, &progress, &progress, "owner", "child-first").is_err()
    );
    assert!(
        attempt_proof::transfer(
            &store,
            &progress,
            &running,
            "owner",
            "child-first",
            &stale_id
        )
        .is_err()
    );
    attempt_proof::claim(
        &store,
        &active,
        "owner",
        "workflow",
        Some(&json!({})),
        "third",
    )
    .unwrap();
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "third").unwrap();
    claim.resume_local_fanout(&active, &wave).unwrap();
    assert!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-first")
            .is_err()
    );
    assert_eq!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-second")
            .unwrap(),
        progress
    );
    assert!(attempt_proof::ClaimedStore::bind(&store, &progress, "owner", "child-first").is_err());
    let child_claim =
        attempt_proof::ClaimedStore::bind(&store, &progress, "owner", "child-second").unwrap();
    let mut child = progress.clone();
    child.status = SessionStatus::Failed;
    child.failure_kind = Some(noko_session::FailureKind::BudgetExceeded);
    child_claim.release_claimed(&progress, &child).unwrap();
    drop(child_claim);
    let receipt = LocalFanoutReceipt {
        status: LocalFanoutStatus::Failed,
        output: None,
        failure_kind: Some(noko_session::FailureKind::BudgetExceeded),
        blocked_by: Vec::new(),
    };
    let mut wrong_reason = receipt.clone();
    wrong_reason.failure_kind = Some(noko_session::FailureKind::AdapterFailure);
    assert!(
        claim
            .settle_local_fanout(&active, &wave, &key, &wrong_reason)
            .is_err()
    );

    assert!(
        store
            .record_child_terminal(
                &key,
                &base.root_session_id,
                &serde_json::to_vec(&receipt).unwrap()
            )
            .is_err()
    );
    let settled = claim
        .settle_local_fanout(&active, &wave, &key, &receipt)
        .unwrap();
    assert_eq!(settled.phase, NestedInvocationPhase::ChildTerminal);
    assert_eq!(
        claim
            .settle_local_fanout(&active, &wave, &key, &receipt)
            .unwrap(),
        settled
    );
    let different = LocalFanoutReceipt {
        status: LocalFanoutStatus::Completed,
        output: Some(json!(1)),
        failure_kind: None,
        blocked_by: Vec::new(),
    };
    assert!(
        claim
            .settle_local_fanout(&active, &wave, &key, &different)
            .is_err()
    );
    assert_eq!(store.list_by_parent(&base.session_id).unwrap().len(), 1);
    drop(claim);
    drop(store);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "third").unwrap();
    assert_eq!(
        claim
            .admit_local_fanout_child(&active, &wave, &key, &initial, "child-second")
            .unwrap()
            .status,
        SessionStatus::Failed
    );
    assert_eq!(
        claim
            .settle_local_fanout(&active, &wave, &key, &receipt)
            .unwrap(),
        settled
    );
}

#[test]
fn local_success_publication_is_atomic_and_survives_reopen() {
    use noko_session::{
        ClaimedSessionStore, LocalFanoutBranch, LocalFanoutReceipt, LocalFanoutStatus,
        LocalFanoutWave,
    };
    let fixture_root = tempfile::tempdir().unwrap();
    let fixture_store = open(&fixture_root);
    let _ = fixture(&fixture_store, 0);
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let base = snap("parent", None, SessionStatus::Created);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    let mut active = base.clone();
    active.status = SessionStatus::Running;
    active.current_step_id = Some(StepId::new("source").unwrap());
    let mut execution = SessionStore::load(&fixture_store, &base.session_id)
        .unwrap()
        .executions
        .remove(0);
    execution.status = ExecutionStatus::Running;
    execution.completed_at = None;
    let execution_id = execution.execution_id.clone();
    active.executions.push(execution);
    attempt_proof::transfer(&store, &base, &active, "owner", "generation", &execution_id).unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({"items":["a"]}));
    staged.executions[0].set_pending_route_publication(json!({"next":"join"}));
    attempt_proof::settle_claimed(
        &store,
        &active,
        &staged,
        "owner",
        "generation",
        &execution_id,
    )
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
        input: json!({"items":["a"]}),
        context: None,
        failure_policy: None,
        concurrency: 1,
        branches: vec![LocalFanoutBranch {
            index: 0,
            item: json!("a"),
            reservation: reservation.clone(),
        }],
    };
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim.pin_local_fanout(&active, &wave).unwrap();
    claim.reserve_local_fanout(&active, &wave, &key).unwrap();
    let mut next = active.clone();
    next.current_step_id = Some(wave.join.clone());
    next.executions[0].status = ExecutionStatus::Completed;
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    assert!(claim.publish_local_fanout(&active, &next, &wave).is_err());
    let mut child = snap(
        reservation.child_session_id.as_str(),
        Some("parent"),
        SessionStatus::Completed,
    );
    child.current_step_id = Some(wave.join.clone());
    let mut terminal = next.executions[0].clone();
    terminal.accepted_output = Some(json!({"ok":true}));
    terminal.set_completes_root_without_output(true);
    let mut cancelled = terminal.clone();
    cancelled.status = ExecutionStatus::Cancelled;
    child.executions.push(cancelled);
    store.save(&child).unwrap();
    let receipt = LocalFanoutReceipt {
        status: LocalFanoutStatus::Completed,
        output: Some(json!({"ok":true})),
        failure_kind: None,
        blocked_by: Vec::new(),
    };
    // A non-Completed, non-Failed terminal is never accepted as an advisory end.
    assert!(
        claim
            .settle_local_fanout(&active, &wave, &key, &receipt)
            .is_err(),
        "a Cancelled terminal with completes_root_without_output must be refused"
    );
    child.executions.clear();
    child.executions.push(terminal);
    store.save(&child).unwrap();
    claim
        .settle_local_fanout(&active, &wave, &key, &receipt)
        .unwrap();
    drop(claim);
    drop(store);
    let store = open(&root);
    let stale = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE workflow_session_claims SET generation='second' WHERE session_id=?1",
                    params![base.session_id.as_str()],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    assert!(stale.publish_local_fanout(&active, &next, &wave).is_err());
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "second").unwrap();
    let mut wrong = next.clone();
    wrong.current_step_id = Some(StepId::new("other").unwrap());
    assert!(claim.publish_local_fanout(&active, &wrong, &wave).is_err());
    claim.publish_local_fanout(&active, &next, &wave).unwrap();
    assert!(claim.publish_local_fanout(&active, &next, &wave).is_err());
    drop(claim);
    drop(stale);
    drop(store);
    let store = open(&root);
    let delivered = SessionStore::load(&store, &base.session_id).unwrap();
    assert_eq!(delivered.current_step_id, Some(wave.join.clone()));
    assert_eq!(delivered.messages.len(), 1);
    assert_eq!(
        store
            .read_local_fanout_join(
                &active.workflow_id,
                &active.session_id,
                &wave.execution,
                &wave.group,
                &wave.join
            )
            .unwrap()
            .unwrap(),
        delivered.messages[0].payload["fanoutJoin"]
    );
    assert_eq!(
        delivered.messages[0].payload["fanoutJoin"]["branches"][0]["output"],
        json!({"ok":true})
    );
}
