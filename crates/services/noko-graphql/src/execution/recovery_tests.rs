use super::*;
use noko_clock::SystemClock;
use noko_registry::mutable::{PinOperation, PinReceipt};
use noko_session::{ExecutionId, ExecutionStatus, StepExecution};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{
    definition_apply::{DefinitionApplyIntent, DefinitionApplySettlement},
    schema,
};
use noko_workflow::model::{NodeId, StepId, WorkflowId, WorkflowSourcePin};
use std::os::unix::fs::PermissionsExt;

#[test]
fn instance_binding_unchanged_resumes_and_missing_or_drifted_digest_fails() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"workflow","nodes":[]})).unwrap(),
    )
    .unwrap();
    let mut trusted = TrustedWorkflow {
        name: "workflow".into(),
        definition,
        payloads: Default::default(),
        catalog: Default::default(),
        actions: vec![],
        max_loop_iterations: 1,
    };
    let digest = "a".repeat(64);
    let binding = launch_overrides::instance_binding("instance", &digest, &trusted);
    let witness = json!({"instanceBinding": binding});
    let admission = json!({"instanceBinding": binding});
    assert!(
        launch_overrides::validate_instance_binding(
            Some("instance"),
            Some(&digest),
            &trusted,
            &witness,
            Some(&admission)
        )
        .is_ok()
    );
    assert!(
        launch_overrides::validate_instance_binding(
            Some("instance"),
            Some(&digest),
            &trusted,
            &witness,
            Some(&json!({}))
        )
        .is_err()
    );
    assert!(
        launch_overrides::validate_instance_binding(
            Some("instance"),
            Some(&digest),
            &trusted,
            &witness,
            Some(&json!({"instanceBinding":{"identity":"instance"}}))
        )
        .is_err()
    );
    trusted.max_loop_iterations = 2;
    assert!(
        launch_overrides::validate_instance_binding(
            Some("instance"),
            Some(&digest),
            &trusted,
            &witness,
            Some(&admission)
        )
        .is_err()
    );
}

fn fixture() -> (SessionSnapshot, DefinitionApplyIntent, serde_json::Value) {
    let now = SystemClock.now();
    let id = SessionId::new("session").unwrap();
    let execution_id = ExecutionId::new("execution").unwrap();
    let step = StepId::new("apply").unwrap();
    let execution = StepExecution {
        execution_id: execution_id.clone(),
        step_id: step.clone(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: serde_json::json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: now,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: serde_json::json!({}),
    };
    let snap = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(step.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![execution],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA256);
    for value in [id.as_str(), execution_id.as_str()] {
        ctx.update(&(value.len() as u64).to_be_bytes());
        ctx.update(value.as_bytes());
    }
    let op = ctx
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let intent = DefinitionApplyIntent {
        owner: "owner".into(),
        session_id: id,
        execution_id,
        step_id: step,
        operation_id: op,
        origin_id: "origin".into(),
        base_revision: "base".into(),
        registry_digest: "tree".into(),
        new_revision: "next".into(),
        context_sha256: "a".repeat(64),
        proposal_sha256: "b".repeat(64),
        request_sha256: "c".repeat(64),
    };
    let admission = serde_json::json!({"version":3,"workflowSource":{"originId":"origin","definitionRevision":"base","mutableRegistryDigest":"tree"}});
    (snap, intent, admission)
}

struct Factory(Option<PinReceipt>, bool);
impl ExecutionFactory for Factory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        unreachable!()
    }
    fn driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        unreachable!()
    }
    fn pin_receipt(&self, _: &PinOperation) -> Result<Option<PinReceipt>, ExecutionRejection> {
        if self.1 {
            Err(unavailable())
        } else {
            Ok(self.0.clone())
        }
    }
}

#[test]
fn recovery_settles_only_an_exact_owned_receipt() {
    for case in 0..12 {
        let root = std::env::temp_dir().join(format!("noko-recovery-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = Arc::new(SqliteStore::from_database(
            schema::open(&root.canonicalize().unwrap()).unwrap(),
        ));
        let (snapshot, intent, admission) = fixture();
        store
            .create_owned_snapshot_with_admission(&snapshot, "owner", "workflow", &admission)
            .unwrap();
        store.begin_definition_apply(&intent).unwrap();
        if !matches!(case, 1 | 5 | 9) {
            store
                .fence_definition_apply(&intent, "transaction")
                .unwrap();
        }
        let mut operation = PinOperation {
            operation_id: intent.operation_id.clone(),
            owner: intent.owner.clone(),
            session_id: intent.session_id.as_str().into(),
            execution_id: intent.execution_id.as_str().into(),
            step_id: intent.step_id.as_str().into(),
            origin_id: intent.origin_id.clone(),
            base_revision: intent.base_revision.clone(),
            base_registry_digest: intent.registry_digest.clone(),
            request_sha256: intent.request_sha256.clone(),
            new_revision: intent.new_revision.clone(),
        };
        if case == 2 {
            operation.request_sha256 = "d".repeat(64);
        }
        let receipt = PinReceipt {
            operation,
            transaction_id: if case == 10 { "other" } else { "transaction" }.into(),
            workflow_id: if case == 3 { "foreign" } else { "workflow" }.into(),
            after: if case == 7 { "" } else { "digest" }.into(),
        };
        let factory = Arc::new(Factory(
            if matches!(case, 1 | 8 | 11) {
                None
            } else {
                Some(receipt)
            },
            case == 11,
        ));
        let provider = SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock));
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"workflow","nodes":[]})).unwrap(),
        )
        .unwrap()
        .with_source_pin(WorkflowSourcePin {
            origin_id: "origin".into(),
            mutable_registry_digest: "changed".into(),
            definition_revision: "next".into(),
        });
        let trusted = TrustedWorkflow {
            name: "workflow".into(),
            definition,
            payloads: Default::default(),
            catalog: Default::default(),
            actions: vec![],
            max_loop_iterations: 1,
        };
        if case == 5 {
            store
                .settle_definition_apply(
                    &intent,
                    &DefinitionApplySettlement::Rejected {
                        reason: "prior".into(),
                    },
                )
                .unwrap();
        }
        if case == 6 {
            store
                .transaction(|tx| {
                    tx.connection()
                        .execute(
                            "INSERT INTO work_cancellations VALUES(?1,1,0)",
                            params![snapshot.session_id.as_str()],
                        )
                        .unwrap();
                    Ok(())
                })
                .unwrap();
        }
        let owner = if case == 4 { "foreign" } else { "owner" };
        let result = provider
            .reconcile_replaced_source(&snapshot.session_id, owner, &snapshot, &trusted)
            .unwrap_err();
        let settlement = store
            .definition_apply(&snapshot.session_id, "owner")
            .unwrap()
            .unwrap()
            .settlement;
        match case {
            0 | 6 => {
                assert_eq!(result.code, "SOURCE_REPLACED_BY_SESSION_APPLY");
                assert_eq!(
                    settlement,
                    Some(DefinitionApplySettlement::Committed {
                        new_revision: "next".into()
                    })
                );
            }
            1 => assert_eq!(
                settlement,
                Some(DefinitionApplySettlement::Rejected {
                    reason: "definition_conflict".into()
                })
            ),
            8 => assert_eq!(
                settlement,
                Some(DefinitionApplySettlement::Rejected {
                    reason: "publication_aborted".into()
                })
            ),
            5 => assert_eq!(
                settlement,
                Some(DefinitionApplySettlement::Rejected {
                    reason: "prior".into()
                })
            ),
            _ => assert_eq!(settlement, None),
        }
        drop(provider);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[test]
fn adopted_commit_saves_lineage_and_retains_uncertain_custody() {
    use noko_session::{ClaimedSessionStore, GitFinalizationStore};
    let root = std::env::temp_dir().join(format!("noko-git-recovery-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap());
    let (snapshot, _, admission) = fixture();
    store
        .create_owned_snapshot_with_admission(&snapshot, "owner", "workflow", &admission)
        .unwrap();
    let execution = &snapshot.executions[0];
    let request = noko_session::GitAttemptRequest {
        session_id: snapshot.session_id.clone(),
        execution_id: execution.execution_id.clone(),
        workflow_id: snapshot.workflow_id.to_string(),
        step_id: execution.step_id.to_string(),
        node_id: execution.node_id.to_string(),
        route: noko_session::GitRoute::Commit,
        capability_digest: "a".repeat(64),
    };
    let record = store.stage_git_attempt(&request, "owner").unwrap();
    store
        .immediate_transaction(|tx| {
            noko_store_sqlite::git_lineage::adopt_recovery(
                tx,
                &record,
                &snapshot,
                "owner",
                "workflow",
                Some(&admission),
                "generation",
            )
            .map_err(|_| StoreError::InvocationConflict)
        })
        .unwrap();
    let claim = noko_store_sqlite::attempt_proof::ClaimedStore::bind(
        &store,
        &snapshot,
        "owner",
        "generation",
    )
    .unwrap();
    let lineage = RecoveryLineage {
        entry_mode: EntryMode::Resume,
        source_session_id: Some(snapshot.session_id.to_string()),
        source_step_id: Some(execution.step_id.to_string()),
        source_step_execution_id: None,
        parent_session_id: None,
        child_session_ids: vec![],
        reason: None,
        input_reuse_policy: "reuse".into(),
        preserved_failure_evidence_refs: vec![],
        root_session_id: Some(snapshot.root_session_id.to_string()),
        attempt_number: None,
    };
    let mut next = snapshot.clone();
    next.recovery_lineage = Some(lineage.clone());
    claim.save_claimed(&snapshot, &next).unwrap();
    assert!(
        noko_store_sqlite::attempt_proof::release_reserved(
            &store,
            &snapshot.session_id,
            "owner",
            "generation"
        )
        .is_err()
    );
    let recovery = RecoveryStore {
        store: &store,
        id: &snapshot.session_id,
        owner: "owner",
        name: "workflow",
        metadata: &snapshot.metadata,
        admission: Some(&admission),
        lineage,
        adopted: Some(&record),
        generation: "generation",
        child_route: None,
        branch_routes: &[],
        reason_changed: false,
        staged_fanout: None,
    };
    assert_eq!(recovery.git_attempt_for_reentry(&request).unwrap(), record);
    let mut wrong = request.clone();
    wrong.capability_digest = "b".repeat(64);
    assert!(recovery.git_attempt_for_reentry(&wrong).is_err());
    let mut failed = next.clone();
    failed.executions[0].status = ExecutionStatus::Failed;
    assert!(
        recovery
            .settle_git_attempt(
                &record,
                &next,
                &failed,
                &noko_session::GitDisposition::Ambiguous
            )
            .is_err()
    );
    assert!(
        noko_store_sqlite::attempt_proof::ClaimedStore::bind(&store, &next, "owner", "stale")
            .is_err()
    );
    assert!(
        noko_store_sqlite::attempt_proof::ClaimedStore::bind(&store, &next, "owner", "generation")
            .is_ok()
    );
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_resumed_staged_fanout_that_ends_cancelled_receives_recovery_lineage() {
    use noko_store_sqlite::attempt_proof;
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let (fixture, _, _) = fixture();
    let admission = json!({});
    let mut base = fixture.clone();
    base.status = SessionStatus::Created;
    base.executions.clear();
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &admission, "generation")
        .unwrap();
    let execution = fixture.executions[0].execution_id.clone();
    attempt_proof::transfer(&store, &base, &fixture, "owner", "generation", &execution).unwrap();
    let mut staged = fixture.clone();
    staged.executions[0].accepted_output = Some(json!({}));
    staged.executions[0].set_pending_route_publication(json!({"next":"join"}));
    attempt_proof::settle_claimed(&store, &fixture, &staged, "owner", "generation", &execution)
        .unwrap();
    let join = StepId::new("join").unwrap();
    let recovery = RecoveryStore {
        store: &store,
        id: &staged.session_id,
        owner: "owner",
        name: "workflow",
        metadata: &staged.metadata,
        admission: Some(&admission),
        lineage: RecoveryLineage {
            entry_mode: EntryMode::Resume,
            source_session_id: Some(staged.session_id.to_string()),
            source_step_id: staged.current_step_id.as_ref().map(ToString::to_string),
            source_step_execution_id: None,
            parent_session_id: None,
            child_session_ids: vec![],
            reason: None,
            input_reuse_policy: "reuse".into(),
            preserved_failure_evidence_refs: vec![],
            root_session_id: Some(staged.root_session_id.to_string()),
            attempt_number: None,
        },
        adopted: None,
        generation: "generation",
        child_route: None,
        branch_routes: &[],
        reason_changed: false,
        staged_fanout: Some((&execution, &join)),
    };
    // The pinned wave keeps its captured snapshot while the source is running.
    assert_eq!(recovery.load(&staged.session_id).unwrap(), staged);

    let mut cancelled = staged.clone();
    cancelled.status = SessionStatus::Cancelled;
    cancelled.failure_kind = Some(noko_session::FailureKind::Cancelled);
    cancelled.executions[0].status = ExecutionStatus::Cancelled;
    cancelled.executions[0].failure_kind = Some(noko_session::FailureKind::Cancelled);
    cancelled.executions[0].completed_at = Some(cancelled.updated_at);
    attempt_proof::finish_claimed_attempt(
        &store,
        &staged,
        &cancelled,
        "owner",
        "generation",
        &execution,
        false,
    )
    .unwrap();

    let loaded = recovery.load(&staged.session_id).unwrap();
    assert_eq!(loaded.recovery_lineage.as_ref(), Some(&recovery.lineage));
    assert_eq!(store.load(&staged.session_id).unwrap(), loaded);

    // A second acknowledged resume records its own reason under its claim.
    let mut second_lineage = recovery.lineage.clone();
    second_lineage.reason = Some("acknowledged a second time".into());
    let second = RecoveryStore {
        lineage: second_lineage.clone(),
        reason_changed: true,
        ..recovery
    };
    let reloaded = second.load(&staged.session_id).unwrap();
    assert_eq!(
        reloaded
            .recovery_lineage
            .as_ref()
            .and_then(|lineage| lineage.reason.as_deref()),
        Some("acknowledged a second time")
    );
    assert_eq!(store.load(&staged.session_id).unwrap(), reloaded);
    // Without a changed reason the stored lineage is left alone.
    let unchanged = RecoveryStore {
        lineage: RecoveryLineage {
            reason: Some("ignored".into()),
            ..second_lineage
        },
        reason_changed: false,
        ..second
    };
    assert_eq!(unchanged.load(&staged.session_id).unwrap(), reloaded);
}
