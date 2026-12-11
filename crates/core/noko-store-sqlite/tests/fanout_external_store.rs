#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_session::{
    ClaimedSessionStore, ExecutionId, ExecutionStatus, FailureKind, InvocationKey,
    LocalFanoutBranch, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave,
    NestedInvocationKind, NestedInvocationStore, NestedReservation, PinnedCallee, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError, callee_journal_bytes,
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

fn pin() -> PinnedCallee {
    PinnedCallee {
        workflow_id: WorkflowId::new("worker").unwrap(),
        definition_digest: "a".repeat(64),
        authority: "owner".into(),
        entry_step_id: StepId::new("branch").unwrap(),
    }
}
fn setup(
    callee: Option<PinnedCallee>,
    branches: usize,
    do_pin: bool,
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
    staged.executions[0].accepted_output = Some(json!({}));
    staged.executions[0].set_pending_route_publication(json!({"next":"join"}));
    attempt_proof::settle_claimed(&store, &active, &staged, "owner", "generation", &execution)
        .unwrap();

    let branches = (0..branches).map(|i| {
        let name = format!("{i}");
        let identity = format!("5:group{name}");
        let key = InvocationKey::derive(&base.session_id, &execution, &identity);
        let mut metadata = json!({"groupId":"group", "index":i, "dispatchVersion":2, "branchId":name, "dependsOn":[], "preCompletedDependsOn":[], "completedBranchIdsDigest":null, "itemVariable":null, "variablesDigest":"0".repeat(64), "stepOutputs":[], "declarationDigest":"0".repeat(64)});
        if let Some(pin) = &callee { metadata["callee"] = json!(pin); }
        LocalFanoutBranch { index:i, item:json!(i), reservation:NestedReservation { key:key.clone(), parent_session_id:base.session_id.clone(), source_step_execution_id:execution.clone(), branch_id:identity, kind:NestedInvocationKind::Fanout, child_session_id:SessionId::new(format!("fanout-{}", key.0)).unwrap(), metadata } }
    }).collect();
    let wave = LocalFanoutWave {
        execution,
        group: "group".into(),
        join: StepId::new("join").unwrap(),
        entry: StepId::new("branch").unwrap(),
        input: json!({}),
        context: None,
        failure_policy: None,
        concurrency: 1,
        branches,
    };
    if do_pin {
        let claim =
            attempt_proof::ClaimedStore::bind(&store, &staged, "owner", "generation").unwrap();
        claim.pin_local_fanout(&staged, &wave).unwrap();
        for branch in &wave.branches {
            claim
                .reserve_local_fanout(&staged, &wave, &branch.reservation.key)
                .unwrap();
        }
    }
    drop(store);
    (root, staged, wave)
}
fn child(wave: &LocalFanoutWave, workflow: &str, status: SessionStatus) -> SessionSnapshot {
    let mut child = snapshot(
        wave.branches[0].reservation.child_session_id.as_str(),
        Some("parent"),
        status,
    );
    child.workflow_id = WorkflowId::new(workflow).unwrap();
    child.current_step_id = Some(wave.entry.clone());
    child
}
#[test]
fn external_wave_pins_callee_journal_bytes() {
    let pin = pin();
    let (root, _, wave) = setup(Some(pin.clone()), 1, true);
    let store = open(&root);
    assert_eq!(
        store
            .hydrate(&wave.branches[0].reservation.key, "callee")
            .unwrap(),
        callee_journal_bytes(Some(&pin), &wave.entry, &wave.join).unwrap()
    );
}
#[test]
fn local_wave_bytes_unchanged_regression() {
    let (root, _, wave) = setup(None, 1, true);
    let store = open(&root);
    assert_eq!(
        store
            .hydrate(&wave.branches[0].reservation.key, "callee")
            .unwrap(),
        serde_json::to_vec(&(&wave.entry, &wave.join)).unwrap()
    );
}
#[test]
fn mixed_callee_wave_rejected() {
    let (root, active, mut wave) = setup(Some(pin()), 2, false);
    wave.branches[1]
        .reservation
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("callee");
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(matches!(
        claim.pin_local_fanout(&active, &wave),
        Err(StoreError::InvocationConflict)
    ));
    wave.branches[1].reservation.metadata["callee"] = json!({"workflowId":"different", "definitionDigest":"a".repeat(64), "authority":"owner", "entryStepId":"branch"});
    assert!(matches!(
        claim.pin_local_fanout(&active, &wave),
        Err(StoreError::InvocationConflict)
    ));
}
#[test]
fn external_admission_requires_callee_workflow_and_entry() {
    let (root, active, wave) = setup(Some(pin()), 1, true);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    let key = &wave.branches[0].reservation.key;
    let mut initial = child(&wave, "workflow", SessionStatus::Created);
    assert!(matches!(
        claim.admit_local_fanout_child(&active, &wave, key, &initial, "child"),
        Err(StoreError::InvocationConflict)
    ));
    initial.workflow_id = pin().workflow_id;
    initial.current_step_id = Some(StepId::new("wrong").unwrap());
    assert!(matches!(
        claim.admit_local_fanout_child(&active, &wave, key, &initial, "child"),
        Err(StoreError::InvocationConflict)
    ));
    initial.current_step_id = Some(wave.entry.clone());
    assert_eq!(
        claim
            .admit_local_fanout_child(&active, &wave, key, &initial, "child")
            .unwrap(),
        initial
    );
    let owned = store
        .load_owned_snapshot_with_admission(&initial.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(owned.workflow_name, "worker");
    let admission = owned.admission.unwrap();
    assert_eq!(admission["calleeDigest"], pin().definition_digest);
    assert_eq!(admission["calleeAuthority"], pin().authority);
}
fn publication(mutate: impl FnOnce(&SqliteStore, &mut SessionSnapshot)) -> Result<(), StoreError> {
    let (root, active, wave) = setup(Some(pin()), 1, true);
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    let mut child = child(&wave, "worker", SessionStatus::Completed);
    let mut execution = active.executions[0].clone();
    execution.status = ExecutionStatus::Completed;
    execution.completed_at = Some(child.created_at);
    execution.accepted_output = Some(json!({"ok":true}));
    execution.metadata = json!({});
    child.executions.push(execution);
    store.save(&child).unwrap();
    let receipt = LocalFanoutReceipt {
        status: LocalFanoutStatus::Completed,
        output: Some(json!({"ok":true})),
        failure_kind: None,
        blocked_by: vec![],
    };
    let key = &wave.branches[0].reservation.key;
    claim.settle_local_fanout(&active, &wave, key, &receipt)?;
    mutate(&store, &mut child);
    assert!(
        store.save(&child).is_ok(),
        "saving mutated child must succeed before publication is tested"
    );
    let mut next = active.clone();
    next.current_step_id = Some(wave.join.clone());
    next.executions[0].status = ExecutionStatus::Completed;
    next.executions[0].completed_at = Some(next.created_at);
    next.executions[0]
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("pendingRoutePublication");
    claim.publish_local_fanout(&active, &next, &wave)
}
#[test]
fn external_publication_accepts_callee_root_output() {
    publication(|_, _| {}).unwrap();
}
#[test]
fn external_publication_rejects_parent_workflow_child() {
    assert!(matches!(
        publication(|_, child| child.workflow_id = WorkflowId::new("workflow").unwrap()),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn external_publication_rejects_changed_terminal_evidence() {
    assert!(matches!(
        publication(|_, child| child.executions[0].accepted_output = Some(json!({"changed": true}))),
        Err(StoreError::InvocationConflict)
    ));
    assert!(matches!(
        publication(|_, child| child.executions[0].status = ExecutionStatus::Running),
        Err(StoreError::InvocationConflict)
    ));
    assert!(matches!(
        publication(|store, child| {
            let execution = child.executions[0].execution_id.clone();
            let key = InvocationKey::derive(&child.session_id, &execution, "nested");
            store
                .reserve(&NestedReservation {
                    key,
                    parent_session_id: child.session_id.clone(),
                    source_step_execution_id: execution,
                    branch_id: "nested".into(),
                    kind: NestedInvocationKind::Fanout,
                    child_session_id: SessionId::new("inner").unwrap(),
                    metadata: json!({}),
                })
                .unwrap();
        }),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn external_entry_can_equal_join_but_local_entry_cannot() {
    let (root, active, mut wave) = setup(Some(pin()), 1, false);
    wave.entry = wave.join.clone();
    wave.branches[0].reservation.metadata["callee"]["entryStepId"] = json!("join");
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    claim.pin_local_fanout(&active, &wave).unwrap();
    let (root, active, mut wave) = setup(None, 1, false);
    wave.entry = wave.join.clone();
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(matches!(
        claim.pin_local_fanout(&active, &wave),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn mismatched_pinned_entry_is_rejected() {
    let (root, active, mut wave) = setup(Some(pin()), 1, false);
    wave.branches[0].reservation.metadata["callee"]["entryStepId"] = json!("other");
    let store = open(&root);
    let claim = attempt_proof::ClaimedStore::bind(&store, &active, "owner", "generation").unwrap();
    assert!(matches!(
        claim.pin_local_fanout(&active, &wave),
        Err(StoreError::InvocationConflict)
    ));
}
