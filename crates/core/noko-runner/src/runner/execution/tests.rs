use super::*;
mod riela_defaults;
mod riela_resume;
use noko_clock::FakeClock;
use noko_session::MemStore;
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, PluginCatalog},
};
use serde_json::json;
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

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
        default_step_timeout_ms: None,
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
async fn legacy_pending_output_does_not_gain_a_commitment_on_resume() {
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
        default_step_timeout_ms: None,
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("legacy-pending-output").unwrap();
    let runner = WorkflowRunner::default();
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
    let mut legacy = store.load(&session).unwrap();
    assert!(legacy.executions[0].output_digest.is_some());
    legacy.executions[0].output_digest = None;
    store.save(&legacy).unwrap();
    driver.fail_publish.store(false, Ordering::SeqCst);
    let completed = runner
        .run_sequential(
            request(&payloads, true, Some(1)),
            &context,
            session.clone(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(completed.executions[0].output_digest, None);
    assert_eq!(
        store.load(&session).unwrap().executions[0].output_digest,
        None
    );
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 1);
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
        default_step_timeout_ms: None,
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
        default_step_timeout_ms: None,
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
                    teardown: None,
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
        default_step_timeout_ms: None,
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
                teardown: None,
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
struct FailureCounter(AtomicUsize);
impl RunEndObserver for FailureCounter {
    fn on_end(&self, event: &RunEvent) {
        assert_eq!(*event, RunEvent::SessionFailed);
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

#[tokio::test]
async fn timeout_and_stall_failure_kinds_are_durable() {
    for kind in [FailureKind::NodeTimeout, FailureKind::Stalled] {
        let store = MemStore::new();
        let driver = FailureDriver(kind.clone());
        let observer = Arc::new(FailureCounter(AtomicUsize::new(0)));
        let observers: Vec<Arc<dyn RunEndObserver>> = vec![observer.clone()];
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(chrono::Utc::now())),
            driver: &driver,
            observers: &observers,
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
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

struct CooperativeTimeoutDriver(AtomicBool);
impl StepExecutionDriver for CooperativeTimeoutDriver {
    fn supports_step_timeout(&self, _: &ValidatedStep) -> bool {
        true
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            cancel.cancelled().await;
            self.0.store(true, Ordering::SeqCst);
            Err(StepFailure {
                kind: FailureKind::Cancelled,
                message: "stopped".into(),
                rerun_restart: None,
                teardown: None,
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        panic!("timed out output must not be published")
    }
}

#[tokio::test]
async fn default_timeout_waits_for_cooperative_cleanup_and_records_reason() {
    let store = MemStore::new();
    let driver = CooperativeTimeoutDriver(AtomicBool::new(false));
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: Some(5),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("timeout-cleanup").unwrap();
    let outcome = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, false, None),
            &context,
            session.clone(),
            &runtime,
        )
        .await;
    assert!(matches!(
        outcome,
        Err(SequentialRunError::Step(StepFailure {
            kind: FailureKind::NodeTimeout,
            ..
        }))
    ));
    assert!(driver.0.load(Ordering::SeqCst));
    let saved = store.load(&session).unwrap();
    assert_eq!(saved.failure_kind, Some(FailureKind::NodeTimeout));
    assert_eq!(
        saved.executions[0].failure_reason.as_deref(),
        Some("step deadline exceeded")
    );
}

#[test]
fn admitted_default_yields_to_authored_step_and_node_timeouts() {
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    for (step_timeout, node_timeout, expected) in [
        (Some(20), Some(30), 20),
        (None, Some(30), 30),
        (None, None, 40),
    ] {
        let mut node = json!({"id":"n", "kind":"agent"});
        if let Some(ms) = node_timeout {
            node["timeoutMs"] = json!(ms);
        }
        let mut step = json!({"id":"s", "nodeId":"n"});
        if let Some(ms) = step_timeout {
            step["timeoutMs"] = json!(ms);
        }
        let wf = WorkflowDefinition::materialize(
            serde_json::from_value(json!({
                "id":"demo", "nodes":[node], "steps":[step]
            }))
            .unwrap(),
        )
        .unwrap();
        let mut req = request(&payloads, false, None);
        req.definition = wf;
        let validated = WorkflowRunner::default().prepare(req, &context).unwrap();
        assert_eq!(
            effective_step_timeout(
                &validated.workflow.steps[0],
                &validated.workflow,
                Some(40),
                None
            ),
            Some(expected)
        );
    }
}

#[test]
fn authored_default_and_step_timeouts_work_without_override() {
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    for (step, expected) in [
        (json!({"id":"s", "nodeId":"n"}), 45),
        (json!({"id":"s", "nodeId":"n", "timeoutMs": 15}), 15),
    ] {
        let wf = WorkflowDefinition::materialize(serde_json::from_value(json!({
            "id":"demo", "defaults":{"nodeTimeoutMs":45, "maxLoopIterations":3}, "nodes":[{"id":"n", "kind":"agent"}], "steps":[step]
        })).unwrap()).unwrap();
        let mut req = request(&payloads, false, None);
        req.definition = wf;
        let validated = WorkflowRunner::default().prepare(req, &context).unwrap();
        assert_eq!(
            effective_step_timeout(
                &validated.workflow.steps[0],
                &validated.workflow,
                None,
                None
            ),
            Some(expected)
        );
    }
}

#[tokio::test]
async fn unsupported_timeout_route_rejected_before_session_save() {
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
        default_step_timeout_ms: Some(10),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("unsupported-timeout").unwrap();
    assert!(matches!(
        WorkflowRunner::default()
            .run_sequential(
                request(&payloads, false, None),
                &context,
                session.clone(),
                &runtime
            )
            .await,
        Err(SequentialRunError::Step(StepFailure {
            kind: FailureKind::PolicyBlocked,
            ..
        }))
    ));
    assert!(matches!(store.load(&session), Err(StoreError::NotFound)));
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 0);
}

#[derive(Default)]
struct ProofTestStore {
    snapshots: MemStore,
    reservation: std::sync::Mutex<Option<(SessionId, ExecutionId)>>,
}
impl SessionStore for ProofTestStore {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.snapshots.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        self.snapshots.save(snapshot)
    }
    fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        let mut reservation = self.reservation.lock().unwrap();
        if reservation.is_some() {
            return Err(StoreError::InvocationConflict);
        }
        *reservation = Some((session.clone(), execution.clone()));
        Ok(())
    }
    fn settle_attempt_proof(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        let mut reservation = self.reservation.lock().unwrap();
        if reservation.as_ref() != Some(&(session.clone(), execution.clone())) {
            return Err(StoreError::InvocationConflict);
        }
        *reservation = None;
        Ok(())
    }
}

struct UnverifiedTimeoutDriver;
impl StepExecutionDriver for UnverifiedTimeoutDriver {
    fn requires_teardown_proof(&self) -> bool {
        true
    }
    fn supports_step_timeout(&self, _: &ValidatedStep) -> bool {
        true
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            cancel.cancelled().await;
            Err(StepFailure {
                kind: FailureKind::Cancelled,
                message: "shutdown unverified".into(),
                rerun_restart: None,
                teardown: Some(crate::attempt::TeardownResult::Unverified),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        panic!("unverified attempt cannot publish")
    }
}

#[tokio::test]
async fn unverified_timeout_does_not_settle_or_notify_completion() {
    let store = ProofTestStore::default();
    let driver = UnverifiedTimeoutDriver;
    let observer = Arc::new(EndCounter(AtomicUsize::new(0)));
    let observers: Vec<Arc<dyn RunEndObserver>> = vec![observer.clone()];
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &observers,
        cancel: CancellationToken::new(),
        default_step_timeout_ms: Some(5),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("unverified-timeout").unwrap();
    let outcome = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, false, None),
            &context,
            session.clone(),
            &runtime,
        )
        .await;
    assert!(matches!(outcome, Err(SequentialRunError::AmbiguousAttempt)));
    let saved = store.load(&session).unwrap();
    assert_eq!(saved.status, SessionStatus::Running);
    assert_eq!(saved.executions[0].status, ExecutionStatus::Running);
    assert_eq!(observer.0.load(Ordering::SeqCst), 0);
    assert_eq!(
        store.reservation.lock().unwrap().as_ref().map(|(id, _)| id),
        Some(&session)
    );
}

#[tokio::test]
async fn durable_reservation_failure_never_falls_back_to_local_dispatch() {
    let store = ProofTestStore::default();
    let existing_session = SessionId::new("existing").unwrap();
    let existing_execution = ExecutionId::new("existing").unwrap();
    store
        .reserve_attempt_proof(&existing_session, &existing_execution)
        .unwrap();
    let driver = UnverifiedTimeoutDriver;
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: Some(5),
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let result = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, false, None),
            &context,
            SessionId::new("reservation-failure").unwrap(),
            &runtime,
        )
        .await;
    assert!(matches!(
        result,
        Err(SequentialRunError::Store(StoreError::InvocationConflict))
    ));
    assert_eq!(
        store.reservation.lock().unwrap().as_ref(),
        Some(&(existing_session, existing_execution))
    );
}

struct IdentityDriver {
    seen: std::sync::Mutex<Vec<Option<noko_session::PluginExecutionIdentity>>>,
    rerun: bool,
}
impl StepExecutionDriver for IdentityDriver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!("runner must pass its owned context")
    }
    fn execute_owned<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        let mut seen = self.seen.lock().unwrap();
        seen.push(owned.map(|proof| proof.identity().clone()));
        let first = seen.len() == 1;
        Box::pin(async move {
            if self.rerun && first {
                Err(StepFailure {
                    kind: FailureKind::Stalled,
                    message: "retry".into(),
                    rerun_restart: Some(1),
                    teardown: Some(crate::attempt::TeardownResult::Verified),
                })
            } else {
                Ok(StagedStepOutput {
                    accepted_output: json!({}),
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
async fn runner_issues_exact_identity_and_withholds_unproven_retry() {
    for retry in [false, true] {
        let store = MemStore::new();
        let driver = IdentityDriver {
            seen: std::sync::Mutex::new(Vec::new()),
            rerun: retry,
        };
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(chrono::Utc::now())),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let session = SessionId::new("identity-run").unwrap();
        let snapshot = WorkflowRunner::default()
            .run_sequential(
                request(&payloads, false, Some(1)),
                &context,
                session.clone(),
                &runtime,
            )
            .await
            .unwrap();
        let seen = driver.seen.lock().unwrap();
        let identity = seen[0].as_ref().unwrap();
        assert_eq!(identity.workflow_execution_id, session);
        assert_eq!(
            identity.step_execution_id,
            snapshot.executions[0].execution_id
        );
        assert_eq!(identity.attempt.get(), 1);
        assert!(identity.predecessors.is_empty());
        if retry {
            assert_eq!(seen.len(), 2);
            assert!(seen[1].is_none());
        }
    }
}

#[tokio::test]
async fn resumed_legacy_replacement_has_no_claimed_predecessor() {
    let store = MemStore::new();
    let initial = Driver {
        dispatches: AtomicUsize::new(0),
        fail_publish: AtomicBool::new(true),
    };
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("legacy-retry").unwrap();
    let initial_runtime = SequentialRun {
        store: &store,
        clock: clock.clone(),
        driver: &initial,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    assert!(
        WorkflowRunner::default()
            .run_sequential(
                request(&payloads, false, Some(1)),
                &context,
                session.clone(),
                &initial_runtime
            )
            .await
            .is_err()
    );
    let mut legacy = store.load(&session).unwrap();
    legacy.executions[0].status = ExecutionStatus::Failed;
    legacy.executions[0].failure_kind = Some(FailureKind::Stalled);
    legacy.executions[0].failure_reason = Some("stall_recovery:rerun:restart=1; legacy".into());
    legacy.executions[0].accepted_output = None;
    store.save(&legacy).unwrap();
    let driver = IdentityDriver {
        seen: std::sync::Mutex::new(Vec::new()),
        rerun: false,
    };
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential(
            request(&payloads, true, Some(1)),
            &context,
            session,
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(result.executions.len(), 2);
    assert_eq!(&*driver.seen.lock().unwrap(), &[None]);
}
