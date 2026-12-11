use super::*;
use crate::{
    dispatch::ObservedBackendEvent,
    preflight::PreflightRequest,
    runner::{WorkflowRunner, execution::SequentialRun},
};
use noko_clock::FakeClock;
use noko_session::{
    AdapterError, AdapterFuture, MemStore, NodeOutcome, SessionId, ToolPolicy, ToolPolicyPreset,
};
use noko_workflow::{
    model::{WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::json;
use std::sync::atomic::{AtomicUsize, Ordering};

#[derive(Default)]
struct ProofStore {
    inner: MemStore,
    attempt: std::sync::Mutex<Option<ExecutionId>>,
}
impl noko_session::SessionStore for ProofStore {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, noko_session::StoreError> {
        self.inner.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), noko_session::StoreError> {
        self.inner.save(snapshot)
    }
    fn reserve_attempt_proof(
        &self,
        _: &SessionId,
        id: &ExecutionId,
    ) -> Result<(), noko_session::StoreError> {
        let mut attempt = self.attempt.lock().unwrap();
        if attempt.is_some() {
            return Err(noko_session::StoreError::InvocationConflict);
        }
        *attempt = Some(id.clone());
        Ok(())
    }
    fn settle_attempt_proof(
        &self,
        _: &SessionId,
        id: &ExecutionId,
    ) -> Result<(), noko_session::StoreError> {
        let mut attempt = self.attempt.lock().unwrap();
        if attempt.as_ref() != Some(id) {
            return Err(noko_session::StoreError::InvocationConflict);
        }
        *attempt = None;
        Ok(())
    }
}
struct Agent(AtomicUsize);
impl MonitoredNodeAdapter for Agent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!({"ok": true}),
            })
        })
    }
}
struct StalledAgent;
impl MonitoredNodeAdapter for StalledAgent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        context: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            context.cancel.cancelled().await;
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
}
struct TimeoutAgent {
    policy: LegacyTeardownPolicy,
    cancelled: Arc<std::sync::atomic::AtomicBool>,
}
impl MonitoredNodeAdapter for TimeoutAgent {
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.policy.clone()
    }
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        context: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            context.cancel.cancelled().await;
            self.cancelled.store(true, Ordering::SeqCst);
            Err(AdapterError("cancelled".into()))
        })
    }
}
struct StopProof(Arc<std::sync::atomic::AtomicBool>);
impl crate::dispatch::LegacyTeardownHook for StopProof {
    fn stop_and_wait<'a>(&'a self, _: &'a AttemptExecutionContext) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0.store(true, Ordering::SeqCst);
            Ok(())
        })
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct Output;
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        if output != json!({"ok": true}) {
            return Err("invalid output".into());
        }
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
async fn drive_observed_attempt(stall: bool) -> Result<(), AdapterError> {
    use crate::library_events::{LibraryEvent, LibraryEvents};
    let session_id = SessionId::new("agent").unwrap();
    let observer = Arc::new(LibraryEvents::new(session_id.clone(), 8));
    let mut events = observer.subscribe();
    let mut policy = resolve_stall_recovery(None, None, None, None);
    if stall {
        policy.enabled = true;
        policy.check_interval_seconds = 1;
        policy.stall_threshold_seconds = 1;
        policy.max_handover_restarts = 0;
    }
    let agent = Arc::new(Agent(AtomicUsize::new(0)));
    let clock = Arc::new(FakeClock::new(Utc::now()));
    let id = NodeId::new("n").unwrap();
    let driver = MonitoredDriver {
        nodes: BTreeMap::from([(
            id,
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter: if stall {
                        Arc::new(StalledAgent)
                    } else {
                        agent.clone()
                    },
                    force_read_only: false,
                },
                payload: NodePayload {
                    input: Value::Null,
                    tool_policy: ToolPolicy {
                        preset: ToolPolicyPreset::Default,
                    },
                },
                stall: policy,
                deadline: None,
                teardown_timeout: Duration::from_secs(1),
            },
        )]),
        clock: clock.clone(),
        receipt: Arc::new(Receipt),
        observer: Some(observer),
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Output),
    };
    let store = ProofStore::default();
    let runtime = SequentialRun {
        store: &store,
        clock: clock.clone(),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runner = WorkflowRunner::default();
    let run = runner.run_sequential(request, &validation, session_id.clone(), &runtime);
    tokio::pin!(run);
    if stall {
        std::future::poll_fn(|cx| {
            assert!(run.as_mut().poll(cx).is_pending());
            std::task::Poll::Ready(())
        })
        .await;
        clock.advance(Duration::from_secs(1));
    }
    let result = run.await;
    assert_eq!(
        events.recv().await.unwrap(),
        LibraryEvent::Session {
            session_id: session_id.clone()
        }
    );
    assert_eq!(
        events.recv().await.unwrap(),
        LibraryEvent::NodeStarted {
            session_id: session_id.clone()
        }
    );
    if stall {
        assert_eq!(
            events.recv().await.unwrap(),
            LibraryEvent::Stall {
                session_id,
                outcome: WatchdogOutcome::FailStalled,
            }
        );
        assert!(result.is_err());
    } else {
        assert_eq!(
            result.unwrap().status,
            noko_session::SessionStatus::Completed
        );
        assert_eq!(agent.0.load(Ordering::SeqCst), 1);
    }
    assert!(store.attempt.lock().unwrap().is_none());
    Ok(())
}
#[tokio::test]
async fn monitored_attempt_emits_session() -> Result<(), AdapterError> {
    drive_observed_attempt(false).await
}

#[tokio::test]
async fn monitored_stall_emits_watchdog_outcome() -> Result<(), AdapterError> {
    drive_observed_attempt(true).await
}

#[tokio::test]
async fn monitored_timeout_cancels_and_proves_teardown() {
    let cancelled = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let proved = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let node = NodeId::new("n").unwrap();
    let policy = resolve_stall_recovery(None, None, None, None);
    let mut driver = MonitoredDriver {
        nodes: BTreeMap::from([(
            node,
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter: Arc::new(TimeoutAgent {
                        policy: LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(StopProof(
                            proved.clone(),
                        ))),
                        cancelled: cancelled.clone(),
                    }),
                    force_read_only: false,
                },
                payload: NodePayload {
                    input: Value::Null,
                    tool_policy: ToolPolicy {
                        preset: ToolPolicyPreset::Default,
                    },
                },
                stall: policy,
                deadline: None,
                teardown_timeout: Duration::from_secs(1),
            },
        )]),
        clock: Arc::new(noko_clock::SystemClock),
        receipt: Arc::new(Receipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Output),
    };
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    use noko_workflow::validate::DefaultValidator;
    let validated = DefaultValidator
        .validate(definition.clone(), &validation)
        .unwrap();
    for (policy, supported) in [
        (LegacyTeardownPolicy::Unverified, false),
        (LegacyTeardownPolicy::Monitored, true),
        (
            LegacyTeardownPolicy::VerifiedBy(Arc::new(StopProof(proved.clone()))),
            true,
        ),
        (
            LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(StopProof(proved.clone()))),
            true,
        ),
    ] {
        driver
            .nodes
            .get_mut(&NodeId::new("n").unwrap())
            .unwrap()
            .kind = MonitoredKind::Agent {
            adapter: Arc::new(TimeoutAgent {
                policy,
                cancelled: cancelled.clone(),
            }),
            force_read_only: false,
        };
        assert_eq!(driver.supports_step_timeout(&validated.steps[0]), supported);
    }
    let store = ProofStore::default();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: Some(20),
    };
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let result = WorkflowRunner::default()
        .run_sequential(
            request,
            &validation,
            SessionId::new("timeout").unwrap(),
            &runtime,
        )
        .await;
    assert!(matches!(
        result,
        Err(crate::runner::execution::SequentialRunError::Step(
            StepFailure {
                kind: FailureKind::NodeTimeout,
                ..
            }
        ))
    ));
    assert!(cancelled.load(Ordering::SeqCst));
    assert!(proved.load(Ordering::SeqCst));
}
