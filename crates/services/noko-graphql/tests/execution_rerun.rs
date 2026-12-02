#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecutionFactory, ExecutionPrincipal, ExecutionRejection, SqliteExecutionProvider,
        TrustedWorkflow,
    },
};
use noko_runner::{
    dispatch::{
        BackendEventReceipt, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredDriver, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError,
    SessionId, SessionSnapshot, SessionStatus, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
};
use tokio::sync::oneshot;

#[path = "execution_rerun/admission.rs"]
mod admission;

struct Output(Mutex<Option<oneshot::Sender<String>>>);
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if step.step.id.as_str() == "start" {
            if let Some(tx) = self.0.lock().unwrap().take() {
                let _ = tx.send(snapshot.session_id.as_str().into());
            }
            Ok(Some(StepId::new("wait").unwrap()))
        } else {
            Ok(None)
        }
    }
}
struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!()
    }
}
struct Factory {
    clock: Arc<dyn Clock>,
    output: Arc<Output>,
}
impl ExecutionFactory for Factory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name != "trusted" || instance.is_some() {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        Ok(TrustedWorkflow { name: "trusted".into(), definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"projection"}], "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}]})).unwrap()).unwrap(), payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 0 })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = self.output.clone();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([
                (NodeId::new("start").unwrap(), DispatchNode::Projection),
                (NodeId::new("wait").unwrap(), DispatchNode::Projection),
            ]),
            monitored: Arc::new(MonitoredDriver {
                nodes: BTreeMap::new(),
                clock: self.clock.clone(),
                receipt: Arc::new(Receipt),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: output.clone(),
            }),
            output,
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
fn principal(id: &str) -> Principal {
    ExecutionPrincipal::for_test(id, Scope::Operate, true)
}
struct LocalRouteFactory(Factory);
impl ExecutionFactory for LocalRouteFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.0.resolve(name, instance)?;
        trusted.definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
            "id":"fixture",
            "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"projection"}],
            "loop":{"gates":[{"id":"gate","stepId":"start"}]},
            "transitions":[
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"primary"}},
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"secondary"}}
            ]
        })).unwrap()).unwrap();
        Ok(trusted)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.0.driver(workflow, _payloads)
    }
}

#[tokio::test]
async fn graphql_rerun_runs_with_source_inbox_and_owner_bound_lineage() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    use noko_session::SessionStore;
    let root = std::env::temp_dir().join(format!("noko-rerun-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(LocalRouteFactory(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
    }));
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
            .with_execution_locks(registry.clone())
            .with_local_routes(),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let execute = schema.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\", runtimeVariables: {primary: true, priorReviewFeedback: \"stale\", findings: [{severity: \"high\", message: \"fix it\", targetStepId: \"wait\"}, {severity: \"low\", message: \"ignore\"}]}, maxSteps: 2, maxLoopIterations: 1}) { sessionId status } }").data(principal("owner"))).await;
    assert!(execute.errors.is_empty(), "{:?}", execute.errors);
    let result = execute.data.into_json().unwrap();
    assert_eq!(result["executeWorkflow"]["status"], "completed");
    let source_id =
        SessionId::new(result["executeWorkflow"]["sessionId"].as_str().unwrap()).unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&source_id, "owner")
        .unwrap()
        .unwrap();
    let commitment = loaded.admission.unwrap();
    assert_eq!(commitment["version"], 2);
    assert_eq!(commitment["defaultTimeoutMs"], Value::Null);
    let before = loaded.snapshot;
    // Preserve the real reviewed prefix, execute the selected target, reopen SQLite,
    // then invoke the ordinary GraphQL path for a different target.
    {
        use noko_runner::{
            preflight::PreflightRequest,
            runner::{WorkflowRunner, execution::SequentialRun, rerun::history::commit_preserved},
        };
        use noko_workflow::validate::{DefaultValidator, ValidationContext};
        let trusted = factory.resolve("trusted", None).unwrap();
        let validation = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let workflow = DefaultValidator
            .validate_with_payloads(trusted.definition.clone(), &trusted.payloads, &validation)
            .unwrap();
        let target = StepId::new("wait").unwrap();
        struct FailWait(DispatchDriver);
        impl noko_runner::runner::execution::StepExecutionDriver for FailWait {
            fn history_input(
                &self,
                step: &ValidatedStep,
                snapshot: &SessionSnapshot,
            ) -> Option<Value> {
                self.0.history_input(step, snapshot)
            }
            fn execute_and_validate<'a>(
                &'a self,
                step: &'a ValidatedStep,
                snapshot: &'a SessionSnapshot,
                execution: &'a noko_session::ExecutionId,
                cancel: tokio_util::sync::CancellationToken,
            ) -> std::pin::Pin<
                Box<
                    dyn std::future::Future<
                            Output = Result<
                                StagedStepOutput,
                                noko_runner::runner::execution::StepFailure,
                            >,
                        > + Send
                        + 'a,
                >,
            > {
                if step.step.id.as_str() == "wait" {
                    Box::pin(async {
                        Err(noko_runner::runner::execution::StepFailure::from(
                            "fixture wait failure".to_owned(),
                        ))
                    })
                } else {
                    self.0
                        .execute_and_validate(step, snapshot, execution, cancel)
                }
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
            ) -> Result<noko_runner::runner::execution::StepPublication, String> {
                self.0.publish_step(step, snapshot, execution)
            }
        }
        let owned = admission::OwnedFirst::new(&store, &commitment);
        let failed_id = SessionId::new("failed-mixed-source").unwrap();
        let failing_driver = FailWait(
            factory
                .driver(&workflow, &trusted.payloads)
                .unwrap()
                .with_local_routes(&trusted.payloads)
                .unwrap(),
        );
        let failing_runtime = SequentialRun {
            store: &owned,
            clock: clock.clone(),
            driver: &failing_driver,
            observers: &[],
            cancel: tokio_util::sync::CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let fresh = PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(2),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        assert!(
            WorkflowRunner::default()
                .run_sequential_with_initial_state_published(
                    fresh,
                    &validation,
                    failed_id.clone(),
                    &failing_runtime,
                    (before.variables.clone(), before.metadata.clone()),
                    store.as_ref()
                )
                .await
                .is_err()
        );
        let failed_source = store.load(&failed_id).unwrap();
        assert_eq!(failed_source.status, SessionStatus::Failed);
        assert!(
            store
                .review_receipt(&failed_id, &failed_source.executions[0].execution_id)
                .unwrap()
                .is_some()
        );
        let mut preserved = failed_source.clone();
        preserved.session_id = SessionId::new("preserved-mixed").unwrap();
        preserved.parent_session_id = Some(failed_source.session_id.clone());
        preserved.status = SessionStatus::Created;
        preserved.current_step_id = Some(target.clone());
        preserved.executions.clear();
        preserved.messages.clear();
        preserved.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":failed_source.session_id.as_str(), "parentSessionId":failed_source.session_id.as_str(), "rootSessionId":failed_source.root_session_id.as_str(), "inputReusePolicy":"source-session"})).unwrap());
        let preserved = commit_preserved(
            store.as_ref(),
            &failed_source,
            preserved,
            &workflow,
            &serde_json::to_value(&trusted.payloads).unwrap(),
            &target,
            ("owner", "trusted"),
        )
        .unwrap();
        assert_eq!(
            preserved.variables["priorReviewFindings"][0]["message"],
            "fix it"
        );
        let driver = factory
            .driver(&workflow, &trusted.payloads)
            .unwrap()
            .with_local_routes(&trusted.payloads)
            .unwrap();
        let runtime = SequentialRun {
            store: store.as_ref(),
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: tokio_util::sync::CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let request = PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: false,
            resume: false,
            rerun: true,
            max_steps: Some(2),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let finished = WorkflowRunner::default()
            .run_sequential_rerun_published(
                request,
                &validation,
                preserved,
                &runtime,
                store.as_ref(),
            )
            .await
            .unwrap();
        assert_eq!(finished.status, SessionStatus::Completed);
        let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
        assert_eq!(reopened.load(&finished.session_id).unwrap(), finished);
        let mixed = schema.execute(Request::new(format!("mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{}\", stepId: \"start\", managerSessionId: \"claimed-manager\"}}) {{ sessionId status }} }}", finished.session_id)).data(principal("owner"))).await;
        assert!(mixed.errors.is_empty(), "{:?}", mixed.errors);
        let mixed_id = SessionId::new(
            mixed.data.into_json().unwrap()["rerunSession"]["sessionId"]
                .as_str()
                .unwrap(),
        )
        .unwrap();
        let mixed = reopened.load(&mixed_id).unwrap();
        assert_eq!(mixed.variables["priorReviewFeedback"], "stale");
        assert!(mixed.variables.get("priorReviewFindings").is_none());
        assert_eq!(mixed.variables["primary"], true);
        assert_eq!(mixed.variables["findings"], before.variables["findings"]);
    }
    let mutation = |step: &str| {
        format!(
            "mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{}\", stepId: \"{}\", managerSessionId: \"claimed-manager\"}}) {{ sessionId status lineage {{ sessionId parentSessionId rootSessionId entryMode sourceStepId }} }} }}",
            source_id, step
        )
    };
    let counts = || {
        let db = schema::open(&root).unwrap();
        let snapshots: i64 = db
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let owners: i64 = db
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflow_execution_owners",
                [],
                |row| row.get(0),
            )
            .unwrap();
        (snapshots, owners)
    };
    let initial_counts = counts();
    for tampered in admission::tampered_loop_admissions(&before)
        .into_iter()
        .chain(admission::tampered_timeout_admissions(&before))
    {
        store.save(&tampered).unwrap();
        let rejected = schema
            .execute(Request::new(mutation("wait")).data(principal("owner")))
            .await;
        assert!(!rejected.errors.is_empty());
        assert_eq!(store.load(&source_id).unwrap(), tampered);
        assert_eq!(counts(), initial_counts);
    }
    store.save(&before).unwrap();
    let mut timeout_source = before.clone();
    timeout_source.metadata["_nokoRecoveryWitness"]["defaultTimeoutMs"] = json!(30000);
    let mut timeout_admission = commitment.clone();
    timeout_admission["defaultTimeoutMs"] = json!(30000);
    store.save(&timeout_source).unwrap();
    admission::set_admission(&root, &source_id, &timeout_admission);
    let rejected = schema
        .execute(Request::new(mutation("wait")).data(principal("owner")))
        .await;
    assert_eq!(rejected.errors.len(), 1, "{:?}", rejected.errors);
    assert!(
        format!("{:?}", rejected.errors).contains("RERUN_TIMEOUT_UNSAFE"),
        "{:?}",
        rejected.errors
    );
    assert!(rejected.errors[0].message.contains("defaultTimeoutMs"));
    admission::set_admission(&root, &source_id, &commitment);
    store.save(&before).unwrap();
    for (owner, step) in [("other", "wait"), ("owner", "absent")] {
        let rejected = schema
            .execute(Request::new(mutation(step)).data(principal(owner)))
            .await;
        assert!(!rejected.errors.is_empty());
        assert_eq!(store.load(&source_id).unwrap(), before);
        assert_eq!(counts(), initial_counts);
    }
    let response = schema
        .execute(Request::new(mutation("wait")).data(principal("owner")))
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let value = response.data.into_json().unwrap();
    let result = &value["rerunSession"];
    assert_eq!(result["status"], "completed");
    assert_eq!(result["lineage"]["entryMode"], "rerun");
    assert_eq!(result["lineage"]["parentSessionId"], source_id.as_str());
    assert_eq!(result["lineage"]["sourceStepId"], "wait");
    let new_id = SessionId::new(result["sessionId"].as_str().unwrap()).unwrap();
    assert_ne!(new_id, source_id);
    let loaded = store
        .load_owned_snapshot_with_admission(&new_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.admission.unwrap(), commitment);
    let destination = loaded.snapshot;
    assert_eq!(
        destination.metadata["_nokoRecoveryWitness"]["defaultTimeoutMs"],
        Value::Null
    );
    assert_eq!(
        destination.metadata["_nokoRecoveryWitness"]["loopOverride"]["input"],
        1
    );
    assert_eq!(destination.status, SessionStatus::Completed);
    assert_eq!(destination.executions.len(), 1);
    assert_eq!(destination.executions[0].step_id.as_str(), "wait");
    assert!(
        store
            .review_receipt(&source_id, &before.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    assert_eq!(
        destination.variables["priorReviewFindings"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        destination.variables["priorReviewFindings"][0]["message"],
        "fix it"
    );
    assert!(
        destination.variables["priorReviewFeedback"]
            .as_str()
            .unwrap()
            .contains("fix it")
    );
    assert_eq!(destination.messages, before.messages);
    let mut forged_overlay = destination.clone();
    forged_overlay.metadata["_nokoReviewOverlayBase"]["primary"] =
        json!({"present": true, "value": false});
    store.save(&forged_overlay).unwrap();
    let chained = schema.execute(Request::new(format!(
        "mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{}\", stepId: \"start\", managerSessionId: \"claimed-manager\"}}) {{ sessionId status }} }}", new_id
    )).data(principal("owner"))).await;
    assert!(chained.errors.is_empty(), "{:?}", chained.errors);
    let chained = chained.data.into_json().unwrap();
    let chained_id =
        SessionId::new(chained["rerunSession"]["sessionId"].as_str().unwrap()).unwrap();
    let chained = store.load(&chained_id).unwrap();
    assert_eq!(chained.variables["priorReviewFeedback"], "stale");
    assert!(chained.variables.get("priorReviewFindings").is_none());
    assert_eq!(chained.variables["primary"], true);
    assert_eq!(chained.variables["findings"], before.variables["findings"]);
    assert!(destination.parent_session_id.is_none());
    assert_eq!(destination.root_session_id, new_id);
    assert_eq!(store.load(&source_id).unwrap(), before);
    let mut nested_source = before.clone();
    nested_source.parent_session_id = Some(SessionId::new("family-parent").unwrap());
    nested_source.root_session_id = SessionId::new("family-root").unwrap();
    store.save(&nested_source).unwrap();
    let nested = schema
        .execute(Request::new(mutation("wait")).data(principal("owner")))
        .await;
    assert!(nested.errors.is_empty(), "{:?}", nested.errors);
    let nested = nested.data.into_json().unwrap();
    let nested_result = &nested["rerunSession"];
    assert_eq!(
        nested_result["lineage"]["parentSessionId"],
        source_id.as_str()
    );
    let nested_id = SessionId::new(nested_result["sessionId"].as_str().unwrap()).unwrap();
    let nested_destination = store.load(&nested_id).unwrap();
    assert_eq!(
        nested_destination.parent_session_id,
        nested_source.parent_session_id
    );
    assert_eq!(
        nested_destination.root_session_id,
        nested_source.root_session_id
    );
    assert_eq!(store.load(&source_id).unwrap(), nested_source);
    // Model an interrupted host after a checked start gate, then reopen SQLite.
    let receipt_run = schema.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\", runtimeVariables: {priorReviewFeedback: \"caller\", findings: [{severity: \"high\", message: \"fix entry\", targetStepId: \"start\"}]}, maxSteps: 2}) { sessionId status } }").data(principal("owner"))).await;
    assert!(receipt_run.errors.is_empty(), "{:?}", receipt_run.errors);
    let receipt_id = SessionId::new(
        receipt_run.data.into_json().unwrap()["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let mut running = store.load(&receipt_id).unwrap();
    running.status = SessionStatus::Running;
    running.executions.truncate(1);
    running.messages.clear();
    assert!(
        noko_runner::runner::rerun::history::recorded_ids(&running.executions[0].input_snapshot)
            .unwrap()
            .is_empty()
    );
    store.save(&running).unwrap();
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    assert_eq!(reopened.load(&receipt_id).unwrap(), running);
    assert!(
        reopened
            .review_receipt(&receipt_id, &running.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    let restarted = Arc::new(
        SqliteExecutionProvider::new(reopened.clone(), factory.clone(), clock.clone())
            .with_execution_locks(registry.clone())
            .with_local_routes(),
    );
    let restarted = Schema::build(
        ExecutionQuery(restarted.clone()),
        ExecutionMutation(restarted),
        EmptySubscription,
    )
    .finish();
    let rerun = |step: &str| {
        format!(
            "mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{}\", stepId: \"{}\"}}) {{ sessionId status }} }}",
            receipt_id, step
        )
    };
    let execution_count = || -> i64 {
        schema::open(&root)
            .unwrap()
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflow_runtime_executions",
                [],
                |row| row.get(0),
            )
            .unwrap()
    };
    let before_rejection = (counts(), execution_count());
    let rejected = restarted
        .execute(Request::new(rerun("start")).data(principal("owner")))
        .await;
    assert!(
        !rejected.errors.is_empty(),
        "unfinished receipt-backed rerun was admitted"
    );
    assert_eq!(
        rejected.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::Value::from("SESSION_CONTROL_UNAVAILABLE"))
    );
    assert_eq!(reopened.load(&receipt_id).unwrap(), running);
    assert_eq!((counts(), execution_count()), before_rejection);
    let no_finding = restarted
        .execute(Request::new(rerun("wait")).data(principal("owner")))
        .await;
    assert!(!no_finding.errors.is_empty());
    assert_eq!(reopened.load(&receipt_id).unwrap(), running);
    assert_eq!((counts(), execution_count()), before_rejection);
    running.status = SessionStatus::Failed;
    reopened.save(&running).unwrap();
    let settled = restarted
        .execute(Request::new(rerun("start")).data(principal("owner")))
        .await;
    assert!(settled.errors.is_empty(), "{:?}", settled.errors);
    let id = SessionId::new(
        settled.data.into_json().unwrap()["rerunSession"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        reopened.load(&id).unwrap().variables["priorReviewFindings"][0]["message"],
        "fix entry"
    );
    drop(restarted);
    drop(reopened);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

mod watchdog_rerun {
    use std::{
        collections::BTreeMap,
        os::unix::fs::PermissionsExt,
        sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };

    use noko_clock::{Clock, FakeClock, SystemClock};
    use noko_graphql::{
        Scope,
        execution::{
            ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
            ExecutionRejection, SqliteExecutionProvider, StallRecoveryInput, StallStrategyInput,
            TrustedWorkflow,
        },
    };
    use noko_runner::{
        dispatch::{
            AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter,
            ObservedBackendEvent,
            driver::{DispatchDriver, DispatchNode},
        },
        runner::{
            dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
            execution::StagedStepOutput,
        },
    };
    use noko_session::{
        AdapterError, AdapterFuture, Attachment, AttachmentProjector, NodeOutcome, NodePayload,
        ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot, StepExecution,
        ToolPolicy, ToolPolicyPreset,
    };
    use noko_store_sqlite::{SqliteStore, schema};
    use noko_workflow::{
        model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
        validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
    };
    use serde_json::{Value, json};
    use tokio::sync::Notify;

    struct Agent {
        calls: Arc<AtomicUsize>,
        started: Arc<Notify>,
        session: Arc<Mutex<Option<String>>>,
        block_first: bool,
    }
    impl MonitoredNodeAdapter for Agent {
        fn execute_monitored<'a>(
            &'a self,
            _: &'a NodePayload,
            context: &'a AttemptExecutionContext,
        ) -> AdapterFuture<'a, NodeOutcome> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            *self.session.lock().unwrap() =
                Some(context.session_envelope.session_id.as_str().to_owned());
            self.started.notify_one();
            if context.step_envelope.step_id.as_str() == "first" && !self.block_first {
                return Box::pin(async { Ok(NodeOutcome { output: json!({}) }) });
            }
            Box::pin(async move {
                context.cancel.cancelled().await;
                Err(AdapterError("cancelled".into()))
            })
        }
    }
    struct Host;
    impl BackendEventReceipt for Host {
        fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
            unreachable!()
        }
    }
    impl AttachmentProjector for Host {
        fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
            unreachable!()
        }
    }
    impl MonitoredOutput for Host {
        fn validate_and_stage(
            &self,
            _: &ValidatedStep,
            output: Value,
        ) -> Result<StagedStepOutput, String> {
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: json!({}),
            })
        }
        fn publish(
            &self,
            step: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            Ok((step.step.id.as_str() == "first").then(|| StepId::new("second").unwrap()))
        }
    }
    struct Factory {
        clock: Arc<FakeClock>,
        calls: Arc<AtomicUsize>,
        started: Arc<Notify>,
        session: Arc<Mutex<Option<String>>>,
        repeated: bool,
        block_first: bool,
    }
    impl Factory {
        fn monitored(&self) -> MonitoredDriver {
            MonitoredDriver {
                nodes: BTreeMap::from([(
                    NodeId::new("work").unwrap(),
                    MonitoredConfig {
                        kind: MonitoredKind::Agent {
                            adapter: Arc::new(Agent {
                                calls: self.calls.clone(),
                                started: self.started.clone(),
                                session: self.session.clone(),
                                block_first: self.block_first,
                            }),
                            force_read_only: true,
                        },
                        payload: NodePayload {
                            input: json!({}),
                            tool_policy: ToolPolicy {
                                preset: ToolPolicyPreset::Default,
                            },
                        },
                        stall: resolve_stall_recovery(None, None, None, None),
                        deadline: None,
                        teardown_timeout: Duration::from_secs(1),
                    },
                )]),
                clock: self.clock.clone(),
                receipt: Arc::new(Host),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: Arc::new(Host),
            }
        }
    }
    impl ExecutionFactory for Factory {
        fn resolve(
            &self,
            name: &str,
            _: Option<&str>,
        ) -> Result<TrustedWorkflow, ExecutionRejection> {
            assert_eq!(name, "trusted");
            Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(if self.repeated { json!({
                    "id":"fixture", "defaults":{"stallRecovery":{"checkIntervalSeconds":5,"stallThresholdSeconds":30}},
                    "nodes":[{"id":"work", "kind":"agent", "stallRecovery":{"stallThresholdSeconds":20}}],
                    "steps":[{"id":"first","nodeId":"work","stallRecovery":{"stallThresholdSeconds":10}}, {"id":"second","nodeId":"work","stallRecovery":{"stallThresholdSeconds":15}}],
                    "transitions":[{"fromStepId":"first","target":{"kind":"local","toStepId":"second"}}]
                }) } else { json!({"id":"fixture", "nodes":[{"id":"work", "kind":"agent"}]}) })
                .unwrap(),
            )
            .unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
        }
        fn driver(
            &self,
            workflow: &ValidatedWorkflow,
            _payloads: &NodePayloads,
        ) -> Result<DispatchDriver, ExecutionRejection> {
            Ok(DispatchDriver {
                workflow: Arc::new(workflow.clone()),
                nodes: BTreeMap::from([(NodeId::new("work").unwrap(), DispatchNode::Monitored)]),
                monitored: Arc::new(self.monitored()),
                output: Arc::new(Host),
                clock: self.clock.clone(),
                plugin_resolver: None,
                plugin_executor: None,
                projector: Arc::new(Host),
                distributed: None,
            })
        }
        fn monitored_driver(
            &self,
            _: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<MonitoredDriver, ExecutionRejection> {
            Ok(self.monitored())
        }
    }
    fn principal(id: &str) -> super::Principal {
        ExecutionPrincipal::for_test(id, Scope::Operate, true)
    }
    fn input() -> ExecuteWorkflowInput {
        ExecuteWorkflowInput {
            workflow_name: "trusted".into(),
            runtime_variables: None,
            instance_identity: None,
            node_patch: None,
            max_steps: Some(1),
            max_concurrency: None,
            max_loop_iterations: None,
            disable_default_loop_guard: None,
            default_timeout_ms: None,
            bot_id: None,
            stall_recovery: Some(StallRecoveryInput {
                enabled: Some(true),
                check_interval_seconds: Some(5),
                stall_threshold_seconds: Some(5),
                nudge_grace_seconds: None,
                strategy: Some(StallStrategyInput::Rerun),
                nudge_prompt: None,
                max_nudges: None,
                max_handover_restarts: Some(0),
                handover_prompt_template: None,
            }),
        }
    }
    #[tokio::test]
    async fn rerun_restores_watchdog_and_stop_cancels_destination() {
        use async_graphql::{EmptySubscription, Request, Schema};
        use noko_graphql::execution::{ExecutionMutation, ExecutionQuery, StopSessionInput};
        use noko_retention::exec_lock::SessionExecutionLockRegistry;
        use noko_session::{SessionStatus, SessionStore};
        let root =
            std::env::temp_dir().join(format!("noko-rerun-watchdog-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let locks = root.join("locks");
        std::fs::create_dir(&locks).unwrap();
        let registry = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&locks, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ));
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let clock = Arc::new(FakeClock::new(SystemClock.now()));
        let calls = Arc::new(AtomicUsize::new(0));
        let started = Arc::new(Notify::new());
        let session = Arc::new(Mutex::new(None));
        let provider = Arc::new(
            SqliteExecutionProvider::new(
                store.clone(),
                Arc::new(Factory {
                    clock: clock.clone(),
                    calls: calls.clone(),
                    started: started.clone(),
                    session: session.clone(),
                    repeated: false,
                    block_first: true,
                }),
                clock,
            )
            .with_execution_locks(registry.clone()),
        );
        let run = {
            let provider = provider.clone();
            tokio::spawn(async move {
                provider
                    .execute_workflow(&principal("owner"), input())
                    .await
            })
        };
        started.notified().await;
        let source_id = SessionId::new(session.lock().unwrap().clone().unwrap()).unwrap();
        let stop = || StopSessionInput {
            workflow_id: "fixture".into(),
            session_id: source_id.as_str().into(),
            reason: None,
            manager_session_id: None,
        };
        provider
            .stop_session(&principal("owner"), stop())
            .await
            .unwrap();
        run.await.unwrap().unwrap();
        let before = store.load(&source_id).unwrap();
        assert_eq!(before.status, SessionStatus::Cancelled);
        let witness = before.metadata["_nokoRecoveryWitness"]["stallRecovery"].clone();
        assert!(witness.is_object());
        let schema = Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider.clone()),
            EmptySubscription,
        )
        .finish();
        let query = format!(
            "mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{}\", stepId: \"work\"}}) {{ sessionId status }} }}",
            source_id
        );
        let rerun = tokio::spawn(async move {
            schema
                .execute(Request::new(query).data(principal("owner")))
                .await
        });
        for _ in 0..10000 {
            if calls.load(Ordering::SeqCst) >= 2 {
                break;
            }
            tokio::task::yield_now().await;
        }
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        let stopped = provider
            .stop_session(&principal("owner"), stop())
            .await
            .unwrap();
        assert_eq!(stopped.status.as_deref(), Some("cancelled"));
        let response = tokio::time::timeout(Duration::from_secs(5), rerun)
            .await
            .unwrap()
            .unwrap();
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        let response = response.data.into_json().unwrap();
        let destination_id =
            SessionId::new(response["rerunSession"]["sessionId"].as_str().unwrap()).unwrap();
        assert_ne!(destination_id, source_id);
        assert_eq!(response["rerunSession"]["status"], "cancelled");
        let destination = store.load(&destination_id).unwrap();
        assert_eq!(
            destination.metadata["_nokoRecoveryWitness"]["stallRecovery"],
            witness
        );
        assert_eq!(store.load(&source_id).unwrap(), before);
        drop(provider);
        drop(store);
        drop(registry);
        std::fs::remove_dir_all(root).unwrap();
    }
}
