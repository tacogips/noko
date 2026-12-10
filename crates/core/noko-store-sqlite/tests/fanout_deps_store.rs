#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_session::{
    ClaimedSessionStore, CommunicationId, ExecutionId, ExecutionStatus, FailureKind, InvocationKey,
    LocalFanoutBranch, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave, MessageDeliveryKind,
    MessageLifecycleStatus, NestedInvocationKind, NestedReservation, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution, WorkflowMessage,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::{
    fanout::FanoutFailurePolicy,
    model::{NodeId, StepId, WorkflowId},
};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}
fn snapshot(id: &str, parent: Option<&str>, status: SessionStatus) -> SessionSnapshot {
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
fn setup(policy: FanoutFailurePolicy) -> (TempDir, SessionSnapshot, LocalFanoutWave) {
    setup_inner(policy, false, true)
}
fn setup_with_third(
    policy: FanoutFailurePolicy,
    third: bool,
) -> (TempDir, SessionSnapshot, LocalFanoutWave) {
    setup_inner(policy, third, true)
}
fn setup_inner(
    policy: FanoutFailurePolicy,
    third: bool,
    pin: bool,
) -> (TempDir, SessionSnapshot, LocalFanoutWave) {
    setup_inner_with_duplicate(policy, third, pin, false)
}
fn setup_inner_with_duplicate(
    policy: FanoutFailurePolicy,
    third: bool,
    pin: bool,
    duplicate: bool,
) -> (TempDir, SessionSnapshot, LocalFanoutWave) {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let base = snapshot("parent", None, SessionStatus::Created);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    let mut active = base.clone();
    active.status = SessionStatus::Running;
    active.current_step_id = Some(StepId::new("source").unwrap());
    let execution = ExecutionId::new("exec").unwrap();
    active.executions.push(StepExecution {
        execution_id: execution.clone(),
        step_id: StepId::new("source").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: active.created_at,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    attempt_proof::transfer(&store, &base, &active, "owner", "generation", &execution).unwrap();
    let mut staged = active.clone();
    if duplicate {
        let identity = serde_json::to_vec(&("parent", "exec", "group")).unwrap();
        staged.messages.push(WorkflowMessage {
            communication_id: CommunicationId::new(format!(
                "fanout-join-{}",
                noko_memory::digest::sha256_hex(&identity)
            ))
            .unwrap(),
            from_step_id: StepId::new("source").unwrap(),
            to_step_id: StepId::new("join").unwrap(),
            source_step_execution_id: ExecutionId::new("exec").unwrap(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: json!({}),
            created_order: 1,
            created_at: staged.created_at,
            transition_condition: None,
        });
    }
    staged.executions[0].accepted_output = Some(json!({}));
    staged.executions[0].set_pending_route_publication(json!({"next":"join"}));
    attempt_proof::settle_claimed(&store, &active, &staged, "owner", "generation", &execution)
        .unwrap();
    let branches = ["a", "b", "c"].iter().take(if third { 3 } else { 2 }).enumerate().map(|(i, name)| {
        let identity = format!("5:group{name}");
        let key = InvocationKey::derive(&base.session_id, &execution, &identity);
        LocalFanoutBranch { index: i, item: json!(name), reservation: NestedReservation { key: key.clone(), parent_session_id: base.session_id.clone(), source_step_execution_id: execution.clone(), branch_id: identity, kind: NestedInvocationKind::Fanout, child_session_id: SessionId::new(format!("fanout-{}", key.0)).unwrap(), metadata: json!({"groupId":"group", "index":i, "dispatchVersion":2, "branchId":name, "dependsOn": if i == 1 { vec!["a"] } else { vec![] }, "preCompletedDependsOn":[], "completedBranchIdsDigest":null, "itemVariable":null, "variablesDigest":"0".repeat(64), "stepOutputs":[], "declarationDigest":"0".repeat(64)}) } }
    }).collect();
    let wave = LocalFanoutWave {
        execution,
        group: "group".into(),
        join: StepId::new("join").unwrap(),
        entry: StepId::new("branch").unwrap(),
        input: json!({}),
        context: None,
        failure_policy: Some(policy),
        concurrency: 1,
        branches,
    };
    let claim = attempt_proof::ClaimedStore::bind(&store, &staged, "owner", "generation").unwrap();
    if pin {
        claim.pin_local_fanout(&staged, &wave).unwrap();
        for branch in &wave.branches {
            claim
                .reserve_local_fanout(&staged, &wave, &branch.reservation.key)
                .unwrap();
        }
    }
    drop(claim);
    drop(store);
    (root, staged, wave)
}
fn child(wave: &LocalFanoutWave, index: usize, status: SessionStatus) -> SessionSnapshot {
    let mut child = snapshot(
        wave.branches[index].reservation.child_session_id.as_str(),
        Some("parent"),
        status,
    );
    child.current_step_id = Some(if status == SessionStatus::Completed {
        wave.join.clone()
    } else {
        wave.entry.clone()
    });
    child
}
fn record(
    store: &SqliteStore,
    active: &SessionSnapshot,
    wave: &LocalFanoutWave,
    index: usize,
    status: LocalFanoutStatus,
) {
    let claim = attempt_proof::ClaimedStore::bind(store, active, "owner", "generation").unwrap();
    let session_status = if status == LocalFanoutStatus::Completed {
        SessionStatus::Completed
    } else {
        SessionStatus::Failed
    };
    let mut snapshot = child(wave, index, session_status);
    let output = if status == LocalFanoutStatus::Completed {
        let mut execution = active.executions[0].clone();
        execution.status = ExecutionStatus::Completed;
        execution.completed_at = Some(snapshot.created_at);
        execution.accepted_output = Some(json!({"ok":true}));
        execution.set_completes_root_without_output(true);
        snapshot.executions.push(execution);
        Some(json!({"ok":true}))
    } else {
        None
    };
    store.save(&snapshot).unwrap();
    let receipt = LocalFanoutReceipt {
        status,
        output,
        failure_kind: snapshot.failure_kind,
        blocked_by: vec![],
    };
    claim
        .settle_local_fanout(
            active,
            wave,
            &wave.branches[index].reservation.key,
            &receipt,
        )
        .unwrap();
}
fn skipped() -> LocalFanoutReceipt {
    LocalFanoutReceipt {
        status: LocalFanoutStatus::Skipped,
        output: None,
        failure_kind: None,
        blocked_by: vec!["a".into()],
    }
}

#[test]
fn shared_workspace_annotation_survives_publication_and_read() {
    let (root, active, mut wave) = setup_inner(FanoutFailurePolicy::CollectAll, false, false);
    for branch in &mut wave.branches {
        branch.reservation.metadata["sharedWorkspace"] = json!(true);
    }
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim.pin_local_fanout(&active, &wave).unwrap();
    for branch in &wave.branches {
        claim
            .reserve_local_fanout(&active, &wave, &branch.reservation.key)
            .unwrap();
    }
    record(&store, &active, &wave, 0, LocalFanoutStatus::Completed);
    record(&store, &active, &wave, 1, LocalFanoutStatus::Completed);
    let mut next = active.clone();
    next.current_step_id = Some(wave.join.clone());
    next.executions[0].status = ExecutionStatus::Completed;
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    claim.publish_local_fanout(&active, &next, &wave).unwrap();
    let delivered = store.load(&active.session_id).unwrap();
    let join = &delivered.messages[0].payload["fanoutJoin"];
    assert_eq!(
        join["writeOwnership"],
        json!({"mode":"shared-workspace", "isolated":false})
    );
    assert_eq!(
        &store
            .read_local_fanout_join(
                &active.workflow_id,
                &active.session_id,
                &wave.execution,
                &wave.group,
                &wave.join
            )
            .unwrap()
            .unwrap(),
        join
    );
}

#[test]
fn dependent_admission_requires_completed_dependency() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    let key = &wave.branches[1].reservation.key;
    let initial = child(&wave, 1, SessionStatus::Created);
    assert!(
        claim
            .admit_local_fanout_child(&active, &wave, key, &initial, "child")
            .is_err()
    );
    record(&store, &active, &wave, 0, LocalFanoutStatus::Completed);
    assert!(
        claim
            .admit_local_fanout_child(&active, &wave, key, &initial, "child")
            .is_ok()
    );
}
#[test]
fn skip_requires_blocking_receipt_and_absent_child() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    let key = &wave.branches[1].reservation.key;
    assert!(
        claim
            .skip_local_fanout_branch(&active, &wave, key, &skipped())
            .is_err()
    );
    record(&store, &active, &wave, 0, LocalFanoutStatus::Failed);
    let result = claim
        .skip_local_fanout_branch(&active, &wave, key, &skipped())
        .unwrap();
    assert_eq!(
        claim
            .skip_local_fanout_branch(&active, &wave, key, &skipped())
            .unwrap(),
        result
    );
    assert!(
        claim
            .admit_local_fanout_child(
                &active,
                &wave,
                key,
                &child(&wave, 1, SessionStatus::Created),
                "child"
            )
            .is_err()
    );
    drop(claim);
    drop(store);
    let (other_root, other_active, other_wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&other_root);
    record(
        &store,
        &other_active,
        &other_wave,
        0,
        LocalFanoutStatus::Failed,
    );
    store
        .save(&child(&other_wave, 1, SessionStatus::Created))
        .unwrap();
    let claim =
        attempt_proof::ClaimedStore::bind(&store, &other_active, "owner", "generation").unwrap();
    assert!(
        claim
            .skip_local_fanout_branch(
                &other_active,
                &other_wave,
                &other_wave.branches[1].reservation.key,
                &skipped()
            )
            .is_err()
    );
}
#[test]
fn publish_with_skipped_under_each_policy() {
    for policy in [
        FanoutFailurePolicy::FailFast,
        FanoutFailurePolicy::CollectAll,
        FanoutFailurePolicy::CollectPartial,
    ] {
        let (root, active, wave) = setup(policy);
        let store = open(&root);
        record(&store, &active, &wave, 0, LocalFanoutStatus::Failed);
        let claim =
            attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
        claim
            .skip_local_fanout_branch(
                &active,
                &wave,
                &wave.branches[1].reservation.key,
                &skipped(),
            )
            .unwrap();
        let mut next = active.clone();
        next.status = SessionStatus::Failed;
        next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
        next.executions[0].status = ExecutionStatus::Failed;
        next.executions[0].failure_kind = Some(FailureKind::FanoutDispatchFailed);
        next.executions[0].completed_at = Some(next.created_at);
        next.executions[0]
            .metadata
            .as_object_mut()
            .unwrap()
            .remove("pendingRoutePublication");
        claim.publish_local_fanout(&active, &next, &wave).unwrap();
        let delivered = store.load(&active.session_id).unwrap();
        let read = store
            .read_local_fanout_join(
                &active.workflow_id,
                &active.session_id,
                &wave.execution,
                &wave.group,
                &wave.join,
            )
            .unwrap()
            .unwrap();
        assert_eq!(read, delivered.messages[0].payload["fanoutJoin"]);
        assert!(claim.publish_local_fanout(&active, &next, &wave).is_err());
        assert_eq!(store.load(&active.session_id).unwrap().messages.len(), 1);
        assert_eq!(
            delivered.messages[0].payload["fanoutJoin"]["branches"][1]["status"],
            json!("skipped")
        );
        assert_eq!(
            delivered.messages[0].payload["fanoutJoin"]["branches"][1]["branchId"],
            json!("b")
        );
        assert_eq!(
            delivered.messages[0].payload["fanoutJoin"]["branches"][1]["blockedBy"],
            json!(["a"])
        );
    }
    let (root, active, wave) = setup_with_third(FanoutFailurePolicy::CollectPartial, true);
    let store = open(&root);
    record(&store, &active, &wave, 0, LocalFanoutStatus::Failed);
    record(&store, &active, &wave, 2, LocalFanoutStatus::Completed);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim
        .skip_local_fanout_branch(
            &active,
            &wave,
            &wave.branches[1].reservation.key,
            &skipped(),
        )
        .unwrap();
    let mut next = active.clone();
    next.current_step_id = Some(wave.join.clone());
    next.executions[0].status = ExecutionStatus::Completed;
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    claim.publish_local_fanout(&active, &next, &wave).unwrap();
    let delivered = store.load(&active.session_id).unwrap();
    let join = &delivered.messages[0].payload["fanoutJoin"];
    assert_eq!(
        &store
            .read_local_fanout_join(
                &active.workflow_id,
                &active.session_id,
                &wave.execution,
                &wave.group,
                &wave.join
            )
            .unwrap()
            .unwrap(),
        join
    );
    assert_eq!(join["branches"][0]["branchId"], json!("c"));
    assert_eq!(join["failedBranches"][1]["status"], json!("skipped"));
}
#[test]
fn fence_blocks_whole_wave_after_reopen() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim
        .fence_local_fanout(&active, &wave, "recovery")
        .unwrap();
    claim
        .fence_local_fanout(&active, &wave, "recovery")
        .unwrap();
    drop(claim);
    drop(store);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(claim.verify_local_fanout_wave(&active, &wave).is_err());
    for branch in &wave.branches {
        assert!(
            claim
                .admit_local_fanout_child(
                    &active,
                    &wave,
                    &branch.reservation.key,
                    &child(&wave, branch.index, SessionStatus::Created),
                    "child"
                )
                .is_err()
        );
    }
}
#[test]
fn verify_wave_rejects_any_fenced_member() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(claim.verify_local_fanout_wave(&active, &wave).is_ok());
    record(&store, &active, &wave, 0, LocalFanoutStatus::Completed);
    claim
        .fence_local_fanout(&active, &wave, "recovery")
        .unwrap();
    assert!(claim.verify_local_fanout_wave(&active, &wave).is_err());
}
#[test]
fn hold_releases_claim_without_snapshot_change_and_recovers() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(claim.hold_local_fanout(&active, &wave).is_err());
    let key = &wave.branches[0].reservation.key;
    let initial = child(&wave, 0, SessionStatus::Created);
    claim
        .admit_local_fanout_child(&active, &wave, key, &initial, "child")
        .unwrap();
    let child_claim =
        attempt_proof::ClaimedStore::bind(&store, &initial, "owner", "child").unwrap();
    let mut suspended = initial.clone();
    suspended.status = SessionStatus::Suspended;
    child_claim.release_claimed(&initial, &suspended).unwrap();
    claim.hold_local_fanout(&active, &wave).unwrap();
    assert_eq!(store.load(&active.session_id).unwrap(), active);
    drop(child_claim);
    drop(claim);
    drop(store);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert_eq!(
        claim
            .recover_local_fanout(&active, &wave.execution, &wave.group)
            .unwrap(),
        wave
    );
}

#[test]
fn dispatch_validation_rejects_invalid_graphs_and_metadata() {
    for case in 0..9 {
        let (root, active, mut wave) = setup_inner(FanoutFailurePolicy::CollectAll, false, false);
        match case {
            0 => {
                wave.branches[1].reservation.metadata["branchId"] = json!("a");
                wave.branches[1].reservation.metadata["dependsOn"] = json!([]);
            }
            1 => wave.branches[1].reservation.metadata["dependsOn"] = json!(["missing"]),
            2 => wave.branches[1].reservation.metadata["dependsOn"] = json!(["b"]),
            3 => wave.branches[0].reservation.metadata["dependsOn"] = json!(["b"]),
            4 => wave.branches[1].reservation.metadata["branchId"] = json!("x".repeat(129)),
            5 => {
                wave.branches[1].reservation.metadata["dependsOn"] =
                    json!((0..256).map(|i| format!("branch-{i}")).collect::<Vec<_>>())
            }
            6 => wave.branches[0].reservation.metadata = json!({"groupId":"group", "index":0}),
            7 => wave.branches[0].reservation.metadata["dispatchVersion"] = json!(3),
            8 => {
                for branch in &mut wave.branches {
                    branch.reservation.metadata = json!({"groupId":"group", "index":branch.index});
                }
                wave.branches[0].reservation.metadata["extra"] = json!(true);
            }
            _ => unreachable!(),
        }
        let store = open(&root);
        let claim =
            attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
        assert!(
            claim.pin_local_fanout(&active, &wave).is_err(),
            "case {case}"
        );
    }
}

#[test]
fn skip_checks_blockers_and_fail_fast_default() {
    let (root, active, wave) = setup(FanoutFailurePolicy::CollectAll);
    let store = open(&root);
    record(&store, &active, &wave, 0, LocalFanoutStatus::Completed);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(
        claim
            .skip_local_fanout_branch(
                &active,
                &wave,
                &wave.branches[1].reservation.key,
                &skipped()
            )
            .is_err()
    );
    drop(claim);
    let (root, active, wave) = setup_with_third(FanoutFailurePolicy::CollectAll, true);
    let store = open(&root);
    record(&store, &active, &wave, 2, LocalFanoutStatus::Failed);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    let mut receipt = skipped();
    receipt.blocked_by = vec!["c".into()];
    assert!(
        claim
            .skip_local_fanout_branch(&active, &wave, &wave.branches[1].reservation.key, &receipt)
            .is_err()
    );
    drop(claim);
    let (root, active, mut wave) = setup_inner(FanoutFailurePolicy::FailFast, true, false);
    wave.failure_policy = None;
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim.pin_local_fanout(&active, &wave).unwrap();
    for branch in &wave.branches {
        claim
            .reserve_local_fanout(&active, &wave, &branch.reservation.key)
            .unwrap();
    }
    record(&store, &active, &wave, 2, LocalFanoutStatus::Failed);
    let mut invalid_receipt = receipt.clone();
    invalid_receipt.blocked_by = vec!["missing".into()];
    assert!(
        claim
            .skip_local_fanout_branch(
                &active,
                &wave,
                &wave.branches[1].reservation.key,
                &invalid_receipt
            )
            .is_err()
    );
    invalid_receipt.blocked_by = vec!["a".into()];
    assert!(
        claim
            .skip_local_fanout_branch(
                &active,
                &wave,
                &wave.branches[1].reservation.key,
                &invalid_receipt
            )
            .is_err()
    );
    claim
        .skip_local_fanout_branch(&active, &wave, &wave.branches[1].reservation.key, &receipt)
        .unwrap();
    receipt.blocked_by.push("a".into());
    assert!(
        claim
            .skip_local_fanout_branch(&active, &wave, &wave.branches[1].reservation.key, &receipt)
            .is_err()
    );
}

#[test]
fn failed_publication_rejects_existing_join_identity() {
    let (root, active, wave) =
        setup_inner_with_duplicate(FanoutFailurePolicy::FailFast, false, true, true);
    let store = open(&root);
    record(&store, &active, &wave, 0, LocalFanoutStatus::Failed);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim
        .skip_local_fanout_branch(
            &active,
            &wave,
            &wave.branches[1].reservation.key,
            &skipped(),
        )
        .unwrap();
    let mut next = active.clone();
    next.status = SessionStatus::Failed;
    next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
    next.executions[0].status = ExecutionStatus::Failed;
    next.executions[0].failure_kind = Some(FailureKind::FanoutDispatchFailed);
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    assert!(claim.publish_local_fanout(&active, &next, &wave).is_err());
    assert_eq!(store.load(&active.session_id).unwrap(), active);
}
