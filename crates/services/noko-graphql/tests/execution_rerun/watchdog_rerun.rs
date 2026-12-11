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
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, NodeOutcome, NodePayload,
    ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot, StepExecution, ToolPolicy,
    ToolPolicyPreset,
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
    registered: Option<Arc<dyn noko_runner::runner::execution::StepExecutionDriver>>,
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
    fn resolve(&self, name: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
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
            monitored: self
                .registered
                .clone()
                .unwrap_or_else(|| Arc::new(self.monitored())),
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
        topic: None,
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
    let root = std::env::temp_dir().join(format!("noko-rerun-watchdog-{}", uuid::Uuid::new_v4()));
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
    // The host registers its direct driver, as a real claimed host does;
    // a stallRecovery override must keep that claim authority.
    let mut factory = Factory {
        clock: clock.clone(),
        calls: calls.clone(),
        started: started.clone(),
        session: session.clone(),
        repeated: false,
        block_first: true,
        registered: None,
    };
    let registered: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(factory.monitored());
    factory.registered = Some(registered.clone());
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), Arc::new(factory), clock)
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "fixture-direct".into(),
                    registered,
                )
                .unwrap(),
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

#[tokio::test]
async fn an_unclaimable_rerun_refusal_names_the_step_kind_and_node() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery, StopSessionInput};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-rerun-refusal-{}", uuid::Uuid::new_v4()));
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
    let started = Arc::new(Notify::new());
    let session = Arc::new(Mutex::new(None));
    let make_factory = |registered| Factory {
        clock: clock.clone(),
        calls: Arc::new(AtomicUsize::new(0)),
        started: started.clone(),
        session: session.clone(),
        repeated: false,
        block_first: true,
        registered,
    };
    let mut claimed = make_factory(None);
    let registered: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(claimed.monitored());
    claimed.registered = Some(registered.clone());
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), Arc::new(claimed), clock.clone())
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "fixture-direct".into(),
                    registered,
                )
                .unwrap(),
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
    provider
        .stop_session(
            &principal("owner"),
            StopSessionInput {
                workflow_id: "fixture".into(),
                session_id: source_id.as_str().into(),
                reason: None,
                manager_session_id: None,
            },
        )
        .await
        .unwrap();
    run.await.unwrap().unwrap();
    // A host with no registered direct driver cannot claim the destination.
    let unclaimed = Arc::new(
        SqliteExecutionProvider::new(store.clone(), Arc::new(make_factory(None)), clock.clone())
            .with_execution_locks(registry.clone()),
    );
    let schema = Schema::build(
        ExecutionQuery(unclaimed.clone()),
        ExecutionMutation(unclaimed),
        EmptySubscription,
    )
    .finish();
    let query = format!(
        "mutation {{ rerunSession(input: {{workflowId: \"fixture\", sessionId: \"{source_id}\", stepId: \"work\"}}) {{ sessionId }} }}"
    );
    let response = schema
        .execute(Request::new(query).data(principal("owner")))
        .await;
    assert_eq!(response.errors.len(), 1, "{:?}", response.errors);
    let message = &response.errors[0].message;
    assert!(
        message.starts_with("Step 'work' (") && message.contains("node 'work'): "),
        "{message}"
    );
    assert!(
        message.contains("cannot run under a durable claim"),
        "{message}"
    );
    drop(schema);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}
