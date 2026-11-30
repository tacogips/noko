use super::*;
use noko_clock::FakeClock;
use noko_session::MemStore;
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, PluginCatalog},
};
use serde_json::json;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

struct Driver {
    dispatches: AtomicUsize,
    fail_publish: AtomicBool,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.dispatches.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({"ok": true}),
                pending_route_publication: json!({"next": null}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if self.fail_publish.load(Ordering::SeqCst) {
            Err("publication interrupted".into())
        } else {
            Ok(None)
        }
    }
}
fn definition() -> WorkflowDefinition {
    WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap()
}
fn request<'a>(
    payloads: &'a NodePayloads,
    resume: bool,
    max_steps: Option<u64>,
) -> PreflightRequest<'a> {
    PreflightRequest {
        definition: definition(),
        payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    }
}
#[tokio::test]
async fn staged_output_replays_without_dispatch_or_budget_charge() {
    let store = MemStore::new();
    let driver = Driver {
        dispatches: AtomicUsize::new(0),
        fail_publish: AtomicBool::new(true),
    };
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
    };
    let runner = WorkflowRunner::default();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("replay").unwrap();
    assert!(matches!(
        runner
            .run_sequential(
                request(&payloads, false, Some(1)),
                &context,
                session.clone(),
                &runtime
            )
            .await,
        Err(SequentialRunError::Publication(_))
    ));
    let interrupted = store.load(&session).unwrap();
    assert_eq!(interrupted.executions.len(), 1);
    assert!(
        interrupted.executions[0]
            .pending_route_publication()
            .is_some()
    );
    driver.fail_publish.store(false, Ordering::SeqCst);
    let done = runner
        .run_sequential(
            request(&payloads, true, Some(1)),
            &context,
            session,
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(done.status, SessionStatus::Completed);
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 1);
    assert_eq!(done.executions.len(), 1);
    assert_eq!(done.executions[0].status, ExecutionStatus::Completed);
}
#[tokio::test]
async fn pending_handover_is_not_dispatched_as_an_ordinary_attempt() {
    let store = MemStore::new();
    let driver = Driver {
        dispatches: AtomicUsize::new(0),
        fail_publish: AtomicBool::new(true),
    };
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
    };
    let runner = WorkflowRunner::default();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("handover-fence").unwrap();
    assert!(matches!(
        runner
            .run_sequential(
                request(&payloads, false, Some(2)),
                &context,
                session.clone(),
                &runtime
            )
            .await,
        Err(SequentialRunError::Publication(_))
    ));
    let mut snapshot = store.load(&session).unwrap();
    snapshot.executions[0].status = ExecutionStatus::Failed;
    snapshot.executions[0].failure_kind = Some(FailureKind::Stalled);
    snapshot.executions[0].failure_reason =
        Some("stall_recovery:handover:restart=1:nudges=2".into());
    snapshot.executions[0].accepted_output = None;
    store.save(&snapshot).unwrap();
    assert!(matches!(
        runner
            .run_sequential(
                request(&payloads, true, Some(2)),
                &context,
                session.clone(),
                &runtime
            )
            .await,
        Err(SequentialRunError::AmbiguousAttempt)
    ));
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 1);
    assert_eq!(store.load(&session).unwrap().executions.len(), 1);
}
#[tokio::test]
async fn budget_zero_settles_without_dispatch() {
    let store = MemStore::new();
    let driver = Driver {
        dispatches: AtomicUsize::new(0),
        fail_publish: AtomicBool::new(false),
    };
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let result = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, false, Some(0)),
            &context,
            SessionId::new("budget").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Failed);
    assert_eq!(result.failure_kind, Some(FailureKind::MaxStepsExceeded));
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 0);
}
struct FailureDriver(FailureKind);

struct EndCounter(AtomicUsize);
impl RunEndObserver for EndCounter {
    fn on_end(&self, event: &RunEvent) {
        if *event == RunEvent::SessionCompleted {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
}

struct RerunDriver(AtomicUsize);
impl StepExecutionDriver for RerunDriver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        let first = self.0.fetch_add(1, Ordering::SeqCst) == 0;
        Box::pin(async move {
            if first {
                Err(StepFailure {
                    kind: FailureKind::Stalled,
                    message: "attempt stalled".into(),
                    rerun_restart: Some(1),
                })
            } else {
                Ok(StagedStepOutput {
                    accepted_output: json!({"ok": true}),
                    pending_route_publication: json!({}),
                })
            }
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

#[tokio::test]
async fn verified_rerun_settles_and_links_replacement_without_step_charge() {
    let store = MemStore::new();
    let driver = RerunDriver(AtomicUsize::new(0));
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let snapshot = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, false, Some(1)),
            &context,
            SessionId::new("rerun").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(snapshot.executions.len(), 2);
    assert!(matches!(
        crate::stall::resume::settlement(&snapshot.executions[0]),
        Some(crate::stall::resume::Settlement::Rerun { restart_index: 1 })
    ));
    assert_eq!(
        snapshot.executions[1].input_snapshot["stallRecovery"]["previousExecutionId"],
        snapshot.executions[0].execution_id.as_str()
    );
    assert_eq!(driver.0.load(Ordering::SeqCst), 2);
}
impl StepExecutionDriver for FailureDriver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async {
            Err(StepFailure {
                kind: self.0.clone(),
                message: "stopped".into(),
                rerun_restart: None,
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        panic!("failed output must not be published")
    }
}
#[tokio::test]
async fn timeout_and_stall_failure_kinds_are_durable() {
    for kind in [FailureKind::NodeTimeout, FailureKind::Stalled] {
        let store = MemStore::new();
        let driver = FailureDriver(kind.clone());
        let observer = Arc::new(EndCounter(AtomicUsize::new(0)));
        let observers: Vec<Arc<dyn RunEndObserver>> = vec![observer.clone()];
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(chrono::Utc::now())),
            driver: &driver,
            observers: &observers,
            cancel: CancellationToken::new(),
        };
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let session = SessionId::new("typed-failure").unwrap();
        assert!(matches!(
            WorkflowRunner::default()
                .run_sequential(
                    request(&payloads, false, Some(1)),
                    &context,
                    session.clone(),
                    &runtime
                )
                .await,
            Err(SequentialRunError::Step(_))
        ));
        let snapshot = store.load(&session).unwrap();
        assert_eq!(snapshot.status, SessionStatus::Failed);
        assert_eq!(snapshot.failure_kind, Some(kind.clone()));
        assert_eq!(snapshot.executions[0].status, ExecutionStatus::Failed);
        assert_eq!(snapshot.executions[0].failure_kind, Some(kind));
        assert_eq!(observer.0.load(Ordering::SeqCst), 1);
    }
}
