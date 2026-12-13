use chrono::Utc;
use noko_runner::runner::rerun::history::{commitment, review_replay};
use noko_session::{
    AcceptedReviewReceipt, ExecutionId, ExecutionStatus, MemStore, ReviewPublisher, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::json;

#[test]
fn accepted_review_replays_filtered_findings_and_rejects_tampering() {
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"fixture", "nodes":[{"id":"review","kind":"projection"}, {"id":"work","kind":"projection"}],
        "loop":{"gates":[{"id":"gate","stepId":"review"}]}
    })).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validated = DefaultValidator
        .validate_with_payloads(
            definition.clone(),
            &payloads,
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    let now = Utc::now();
    let session_id = SessionId::new("source").unwrap();
    let output = json!({"findings":[{"severity":"high","message":"repair","targetStepId":"work"},{"severity":"low","message":"ignore"},{"severity":"mid","message":"other","targetStepId":"other"}]});
    let mut execution = StepExecution {
        execution_id: ExecutionId::new("exec").unwrap(),
        step_id: StepId::new("review").unwrap(),
        node_id: NodeId::new("review").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Completed,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: Some(output.clone()),
        output_digest: None,
        started_at: now,
        completed_at: Some(now),
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    };
    execution
        .set_accepted_review_receipt(&AcceptedReviewReceipt {
            gate_id: "gate".into(),
            workflow_digest: commitment(&serde_json::to_value(definition.authored()).unwrap()),
            output_digest: commitment(&output),
        })
        .unwrap();
    let mut source = SessionSnapshot {
        session_id: session_id.clone(),
        root_session_id: session_id,
        parent_session_id: None,
        workflow_id: definition.authored().id.clone(),
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![execution],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let store = MemStore::new();
    store.save(&source).unwrap();
    let untrusted =
        review_replay(&store, &source, &validated, &StepId::new("work").unwrap()).unwrap();
    assert!(untrusted.variables.is_empty());
    let receipt = source.executions[0]
        .accepted_review_receipt()
        .unwrap()
        .unwrap();
    let mut cancelled = source.clone();
    cancelled.status = SessionStatus::Cancelled;
    assert!(
        store
            .save_published_review(&cancelled, &cancelled.executions[0].execution_id, &receipt)
            .is_err()
    );
    assert_eq!(
        store
            .review_receipt(&cancelled.session_id, &cancelled.executions[0].execution_id)
            .unwrap(),
        None
    );
    store
        .save_published_review(&source, &source.executions[0].execution_id, &receipt)
        .unwrap();
    let target = StepId::new("work").unwrap();
    let replay = review_replay(&store, &source, &validated, &target).unwrap();
    assert_eq!(replay.execution_ids.len(), 1);
    assert!(replay.ancestors.is_empty());
    let findings = replay.variables["priorReviewFindings"].as_array().unwrap();
    assert_eq!(findings.len(), 1);
    assert_eq!(findings[0]["message"], "repair");
    source.executions[0].accepted_output = Some(json!({"findings":[]}));
    assert!(review_replay(&store, &source, &validated, &target).is_err());
    source.executions[0].metadata = json!({"acceptedReviewReceipt": {"gateId":"gate"}});
    assert!(review_replay(&store, &source, &validated, &target).is_err());
}

#[cfg(unix)]
#[tokio::test]
async fn checked_publisher_receipt_survives_sqlite_reopen_and_replays() {
    use noko_clock::FakeClock;
    use noko_runner::{
        preflight::PreflightRequest,
        runner::{
            WorkflowRunner,
            dispatch::MonitoredOutput,
            execution::{
                SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
            },
            local_routes::LocalRoutePublisher,
        },
    };
    use noko_session::{ExecutionId, ReviewPublisher, SessionStore, StoreError};
    use noko_store_sqlite::{SqliteStore, schema};
    use noko_workflow::validate::ValidatedStep;
    use std::{
        future::Future,
        os::unix::fs::PermissionsExt,
        pin::Pin,
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
    };
    use tokio_util::sync::CancellationToken;

    struct Driver(LocalRoutePublisher, AtomicUsize);
    impl StepExecutionDriver for Driver {
        fn execute_and_validate<'a>(
            &'a self,
            step: &'a ValidatedStep,
            snapshot: &'a SessionSnapshot,
            _: &'a ExecutionId,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Box::pin(async move {
                self.1.fetch_add(1, Ordering::SeqCst);
                self.0.validate_in_session(step, snapshot, json!({"findings":[{"severity":"high", "message":"fix it", "targetStepId":"review"}]}))
            })
        }
        fn publish(
            &self,
            step: &ValidatedStep,
            snapshot: &SessionSnapshot,
            execution: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            self.0.publish(step, snapshot, execution)
        }
        fn publish_step(
            &self,
            step: &ValidatedStep,
            snapshot: &SessionSnapshot,
            execution: &StepExecution,
        ) -> Result<StepPublication, String> {
            self.0.publish_step(step, snapshot, execution)
        }
    }
    struct Interrupted<'a>(&'a SqliteStore);
    impl ReviewPublisher for Interrupted<'_> {
        fn save_review_stage(
            &self,
            snapshot: &SessionSnapshot,
            execution: &ExecutionId,
        ) -> Result<(), StoreError> {
            self.0.save_review_stage(snapshot, execution)
        }
        fn check_review_stage(
            &self,
            snapshot: &SessionSnapshot,
            execution: &ExecutionId,
        ) -> Result<bool, StoreError> {
            self.0.check_review_stage(snapshot, execution)
        }
        fn save_published_review(
            &self,
            _: &SessionSnapshot,
            _: &ExecutionId,
            _: &AcceptedReviewReceipt,
        ) -> Result<(), StoreError> {
            Err(StoreError::Backend("interrupted".into()))
        }
    }
    struct InterruptedMem<'a>(&'a MemStore);
    impl ReviewPublisher for InterruptedMem<'_> {
        fn save_review_stage(
            &self,
            snapshot: &SessionSnapshot,
            execution: &ExecutionId,
        ) -> Result<(), StoreError> {
            self.0.save_review_stage(snapshot, execution)
        }
        fn check_review_stage(
            &self,
            snapshot: &SessionSnapshot,
            execution: &ExecutionId,
        ) -> Result<bool, StoreError> {
            self.0.check_review_stage(snapshot, execution)
        }
        fn save_published_review(
            &self,
            _: &SessionSnapshot,
            _: &ExecutionId,
            _: &AcceptedReviewReceipt,
        ) -> Result<(), StoreError> {
            Err(StoreError::Backend("interrupted".into()))
        }
    }
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"review", "kind":"projection"}], "loop":{"gates":[{"id":"gate", "stepId":"review"}]}})).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let validated = DefaultValidator
        .validate_with_payloads(definition.clone(), &payloads, &context)
        .unwrap();
    let driver = Driver(
        LocalRoutePublisher::new(Arc::new(validated.clone()), &payloads).unwrap(),
        AtomicUsize::new(0),
    );
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let clock = Arc::new(FakeClock::new(Utc::now()));
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let request = || PreflightRequest {
        definition: definition.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let mem = MemStore::new();
    let mem_runtime = SequentialRun {
        store: &mem,
        clock: runtime.clock.clone(),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let mem_id = SessionId::new("memory-interrupted-review").unwrap();
    assert!(
        WorkflowRunner::default()
            .run_sequential_published(
                request(),
                &context,
                mem_id.clone(),
                &mem_runtime,
                &InterruptedMem(&mem)
            )
            .await
            .is_err()
    );
    let mem_stage = mem.load(&mem_id).unwrap();
    let execution_id = mem_stage.executions[0].execution_id.clone();
    let mut ambiguous = mem_stage.clone();
    let mut conflicting = ambiguous.executions[0].clone();
    conflicting.accepted_output = Some(json!({"findings":[]}));
    ambiguous.executions.push(conflicting);
    mem.save(&ambiguous).unwrap();
    assert!(!mem.check_review_stage(&ambiguous, &execution_id).unwrap());
    let resume_mem = || {
        let mut value = request();
        value.fresh = false;
        value.resume = true;
        value
    };
    let before_resume = driver.1.load(Ordering::SeqCst);
    assert!(
        WorkflowRunner::default()
            .run_sequential_published(resume_mem(), &context, mem_id.clone(), &mem_runtime, &mem)
            .await
            .is_err()
    );
    assert_eq!(mem.review_receipt(&mem_id, &execution_id).unwrap(), None);
    mem.save(&mem_stage).unwrap();
    WorkflowRunner::default()
        .run_sequential_published(resume_mem(), &context, mem_id.clone(), &mem_runtime, &mem)
        .await
        .unwrap();
    assert_eq!(driver.1.load(Ordering::SeqCst), before_resume);
    assert!(
        mem.review_receipt(&mem_id, &execution_id)
            .unwrap()
            .is_some()
    );
    let unprivileged = SessionId::new("unprivileged-review").unwrap();
    assert!(
        WorkflowRunner::default()
            .run_sequential(request(), &context, unprivileged.clone(), &runtime)
            .await
            .is_err()
    );
    let staged = store.load(&unprivileged).unwrap();
    assert_eq!(
        store
            .review_receipt(&unprivileged, &staged.executions[0].execution_id)
            .unwrap(),
        None
    );
    let interrupted = SessionId::new("interrupted-review").unwrap();
    assert!(
        WorkflowRunner::default()
            .run_sequential_published(
                request(),
                &context,
                interrupted.clone(),
                &runtime,
                &Interrupted(&store)
            )
            .await
            .is_err()
    );
    let genuine_stage = store.load(&interrupted).unwrap();
    store
        .transaction(|tx| {
            let canonical: String = tx
                .connection()
                .query_row(
                    "SELECT execution_json FROM workflow_review_stages WHERE session_id=?1",
                    params![interrupted.as_str()],
                    |row| row.get(0),
                )
                .map_err(|error| StoreError::Backend(error.to_string()))?;
            let sorted = r#"{"message":"fix it","severity":"high","targetStepId":"review"}"#;
            let legacy = r#"{"targetStepId":"review","severity":"high","message":"fix it"}"#;
            assert!(canonical.contains(sorted));
            let legacy_text = canonical.replace(sorted, legacy);
            tx.connection()
                .execute(
                    "UPDATE workflow_review_stages SET execution_json=?1 WHERE session_id=?2",
                    params![&legacy_text, interrupted.as_str()],
                )
                .map_err(|error| StoreError::Backend(error.to_string()))?;
            Ok(())
        })
        .unwrap();
    let mut foreign_stage = genuine_stage.clone();
    foreign_stage.session_id = SessionId::new("foreign-review").unwrap();
    foreign_stage.root_session_id = foreign_stage.session_id.clone();
    foreign_stage.executions[0].execution_id = ExecutionId::new("foreign-execution").unwrap();
    store.save(&foreign_stage).unwrap();
    let reopened_for_resume = SqliteStore::from_database(schema::open(&path).unwrap());
    let resume_runtime = SequentialRun {
        store: &reopened_for_resume,
        clock: runtime.clock.clone(),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let resume = || {
        let mut value = request();
        value.fresh = false;
        value.resume = true;
        value
    };
    let dispatched = driver.1.load(Ordering::SeqCst);
    assert!(
        WorkflowRunner::default()
            .run_sequential_published(
                resume(),
                &context,
                foreign_stage.session_id.clone(),
                &resume_runtime,
                &reopened_for_resume
            )
            .await
            .is_err()
    );
    assert_eq!(
        reopened_for_resume
            .review_receipt(
                &foreign_stage.session_id,
                &foreign_stage.executions[0].execution_id
            )
            .unwrap(),
        None
    );
    let foreign = reopened_for_resume.load(&foreign_stage.session_id).unwrap();
    assert!(
        review_replay(
            &reopened_for_resume,
            &foreign,
            &validated,
            &StepId::new("review").unwrap()
        )
        .unwrap()
        .variables
        .is_empty()
    );
    WorkflowRunner::default()
        .run_sequential_published(
            resume(),
            &context,
            interrupted.clone(),
            &resume_runtime,
            &reopened_for_resume,
        )
        .await
        .unwrap();
    assert_eq!(driver.1.load(Ordering::SeqCst), dispatched);
    assert!(
        reopened_for_resume
            .review_receipt(&interrupted, &genuine_stage.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    drop(resume_runtime);
    drop(reopened_for_resume);
    let id = SessionId::new("published-review").unwrap();
    WorkflowRunner::default()
        .run_sequential_published(request(), &context, id.clone(), &runtime, &store)
        .await
        .unwrap();
    drop(runtime);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let recovered = reopened.load(&interrupted).unwrap();
    assert_eq!(
        review_replay(
            &reopened,
            &recovered,
            &validated,
            &StepId::new("review").unwrap()
        )
        .unwrap()
        .variables["priorReviewFindings"][0]["message"],
        "fix it"
    );
    let source = reopened.load(&id).unwrap();
    assert!(
        reopened
            .review_receipt(&id, &source.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    let replay = review_replay(
        &reopened,
        &source,
        &validated,
        &StepId::new("review").unwrap(),
    )
    .unwrap();
    assert_eq!(
        replay.variables["priorReviewFindings"][0]["message"],
        "fix it"
    );
    let mut forged = source.clone();
    forged.session_id = SessionId::new("forged-review").unwrap();
    forged.root_session_id = forged.session_id.clone();
    let receipt = reopened
        .review_receipt(&id, &source.executions[0].execution_id)
        .unwrap()
        .unwrap();
    forged.executions[0]
        .set_accepted_review_receipt(&receipt)
        .unwrap();
    reopened.save(&forged).unwrap();
    drop(reopened);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let forged = reopened.load(&forged.session_id).unwrap();
    assert!(
        review_replay(
            &reopened,
            &forged,
            &validated,
            &StepId::new("review").unwrap()
        )
        .unwrap()
        .variables
        .is_empty()
    );
}

#[cfg(unix)]
#[test]
fn preserved_replay_fences_review_ancestor_and_survives_reopen() {
    use noko_runner::runner::rerun::history::{attach, commit_preserved};
    use noko_session::SessionStore;
    use noko_store_sqlite::{SqliteStore, schema};
    use std::os::unix::fs::PermissionsExt;
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"fixture", "nodes":[{"id":"review","kind":"projection"},{"id":"work","kind":"projection"}],
        "transitions":[{"fromStepId":"review","target":{"kind":"local","toStepId":"work"}}],
        "loop":{"gates":[{"id":"gate","stepId":"review"}]}
    })).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let payload_value = serde_json::to_value(&payloads).unwrap();
    let catalog = PluginCatalog::default();
    let workflow = DefaultValidator
        .validate_with_payloads(
            definition.clone(),
            &payloads,
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    let now = Utc::now();
    let ancestor_id = SessionId::new("review-ancestor").unwrap();
    let source_id = SessionId::new("review-source").unwrap();
    let target = StepId::new("work").unwrap();
    let output = json!({"findings":[{"severity":"high","message":"repair ancestor"}]});
    let mut execution = StepExecution {
        execution_id: ExecutionId::new("original-review").unwrap(),
        step_id: StepId::new("review").unwrap(),
        node_id: NodeId::new("review").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Completed,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: Some(output.clone()),
        output_digest: None,
        started_at: now,
        completed_at: Some(now),
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    };
    execution
        .set_accepted_review_receipt(&AcceptedReviewReceipt {
            gate_id: "gate".into(),
            workflow_digest: commitment(&serde_json::to_value(definition.authored()).unwrap()),
            output_digest: commitment(&output),
        })
        .unwrap();
    let mut ancestor = SessionSnapshot {
        session_id: ancestor_id.clone(),
        root_session_id: ancestor_id.clone(),
        parent_session_id: None,
        workflow_id: definition.authored().id.clone(),
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![execution],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let workflow_value = serde_json::to_value(definition.authored()).unwrap();
    let input = noko_session::resolve_inbox(&ancestor, &StepId::new("review").unwrap()).unwrap();
    attach(
        &mut ancestor.executions[0].input_snapshot,
        &workflow_value,
        &payload_value,
        &input,
        &json!({}),
    );
    let mut source = ancestor.clone();
    source.session_id = source_id.clone();
    source.root_session_id = ancestor_id.clone();
    source.parent_session_id = Some(ancestor_id.clone());
    source.executions[0].execution_id = ExecutionId::new("imported-review").unwrap();
    source.executions[0].set_imported_from(json!({"sessionId":ancestor_id.as_str(), "executionId":"original-review", "communicationIds":{}}));
    let mut failed = source.executions[0].clone();
    failed.execution_id = ExecutionId::new("failed-work").unwrap();
    failed.step_id = target.clone();
    failed.node_id = NodeId::new("work").unwrap();
    failed.status = ExecutionStatus::Failed;
    failed.accepted_output = None;
    failed.metadata = json!({});
    source.executions.push(failed);
    let input = noko_session::resolve_inbox(&source, &target).unwrap();
    attach(
        &mut source.executions[1].input_snapshot,
        &workflow_value,
        &payload_value,
        &input,
        &json!({}),
    );
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    store
        .create_owned_snapshot(&ancestor, "owner", "fixture")
        .unwrap();
    let receipt = ancestor.executions[0]
        .accepted_review_receipt()
        .unwrap()
        .unwrap();
    store
        .save_published_review(&ancestor, &ancestor.executions[0].execution_id, &receipt)
        .unwrap();
    store
        .create_owned_snapshot(&source, "owner", "fixture")
        .unwrap();
    let mut destination = source.clone();
    destination.session_id = SessionId::new("review-destination").unwrap();
    destination.parent_session_id = Some(source_id.clone());
    destination.status = SessionStatus::Created;
    destination.current_step_id = Some(target.clone());
    destination.executions.clear();
    destination.messages.clear();
    destination.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":source_id.as_str(), "parentSessionId":source_id.as_str(), "rootSessionId":ancestor_id.as_str(), "inputReusePolicy":"source-session"})).unwrap());
    let committed = commit_preserved(
        &store,
        &source,
        destination,
        &workflow,
        &payload_value,
        &target,
        ("owner", "fixture"),
    )
    .unwrap();
    assert_eq!(
        committed.variables["priorReviewFindings"][0]["message"],
        "repair ancestor"
    );
    assert_eq!(committed.executions.len(), 1);
    assert_eq!(
        committed.executions[0]
            .imported_execution_source()
            .unwrap()
            .unwrap()
            .session_id,
        source_id
    );
    // A source may have progressed past the rerun target before a later failure.
    // The imported review then lies outside the preserved prefix but still supplies findings.
    let mut later_source = source.clone();
    later_source.session_id = SessionId::new("later-review-source").unwrap();
    let mut completed_target = source.executions[0].clone();
    completed_target.execution_id = ExecutionId::new("earlier-review").unwrap();
    completed_target.metadata = json!({});
    completed_target.status = ExecutionStatus::Completed;
    completed_target.accepted_output = Some(json!({}));
    later_source.executions = vec![completed_target, source.executions[0].clone()];
    store
        .create_owned_snapshot(&later_source, "owner", "fixture")
        .unwrap();
    let mut later_destination = committed.clone();
    later_destination.session_id = SessionId::new("later-review-destination").unwrap();
    later_destination.parent_session_id = Some(later_source.session_id.clone());
    later_destination.executions.clear();
    later_destination.messages.clear();
    let later_target = StepId::new("review").unwrap();
    later_destination.current_step_id = Some(later_target.clone());
    later_destination.variables = json!({});
    later_destination.recovery_lineage = Some(serde_json::from_value(json!({
        "entryMode":"rerun", "sourceSessionId":later_source.session_id.as_str(),
        "parentSessionId":later_source.session_id.as_str(), "rootSessionId":ancestor_id.as_str(),
        "inputReusePolicy":"source-session"
    })).unwrap());
    let later = commit_preserved(
        &store,
        &later_source,
        later_destination,
        &workflow,
        &payload_value,
        &later_target,
        ("owner", "fixture"),
    )
    .unwrap();
    assert!(later.executions.is_empty());
    assert_eq!(
        later.variables["priorReviewFindings"][0]["message"],
        "repair ancestor"
    );
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(reopened.load(&committed.session_id).unwrap(), committed);
    assert_eq!(reopened.load(&later.session_id).unwrap(), later);
    assert_eq!(reopened.load(&ancestor_id).unwrap(), ancestor);
}
