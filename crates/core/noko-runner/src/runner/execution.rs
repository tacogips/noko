//! Sequential session orchestration over injected execution and publication hooks.

use std::{future::Future, pin::Pin, sync::Arc};

use noko_clock::Clock;
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, RunEndObserver, RunEvent, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError,
};
use noko_workflow::{
    model::StepId,
    validate::{ValidatedStep, ValidationContext},
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{RunnerPreparationError, WorkflowRunner};
use crate::preflight::PreflightRequest;

/// Accepted output and durable publication marker provided by a validating driver.
pub struct StagedStepOutput {
    pub accepted_output: Value,
    pub pending_route_publication: Value,
}

/// Typed execution failure preserved when the session is settled.
#[derive(Debug, thiserror::Error)]
#[error("{message}")]
pub struct StepFailure {
    pub kind: FailureKind,
    pub message: String,
    /// A verified, drained watchdog rerun with its shared one-based restart index.
    pub rerun_restart: Option<u32>,
}

impl From<String> for StepFailure {
    fn from(message: String) -> Self {
        Self {
            kind: FailureKind::AdapterFailure,
            message,
            rerun_restart: None,
        }
    }
}

/// Host-owned dispatch, validation and publication seam. Implementations must validate
/// output before returning it from `execute_and_validate` and make `publish` idempotent.
pub trait StepExecutionDriver: Send + Sync {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>;
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String>;
}

/// Dependencies for sequential orchestration; concrete execution remains injected.
pub struct SequentialRun<'a> {
    pub store: &'a dyn SessionStore,
    pub clock: Arc<dyn Clock>,
    pub driver: &'a dyn StepExecutionDriver,
    pub observers: &'a [Arc<dyn RunEndObserver>],
    pub cancel: CancellationToken,
}

/// Error returned while preparing or executing a session.
#[derive(Debug, thiserror::Error)]
pub enum SequentialRunError {
    #[error(transparent)]
    Preparation(#[from] RunnerPreparationError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error("session already exists")]
    SessionExists,
    #[error("session is incompatible with this run")]
    InvalidSession,
    #[error("step is absent from validated workflow")]
    MissingStep,
    #[error("running execution has no accepted publication to replay")]
    AmbiguousAttempt,
    #[error("step execution failed: {0}")]
    Step(StepFailure),
    #[error("route publication failed: {0}")]
    Publication(String),
}

impl WorkflowRunner {
    /// Execute a fresh or resumed run through injected step hooks. Rerun history and
    /// concrete node, memory and watchdog integration are not supplied by this seam.
    pub async fn run_sequential(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        let resume = request.resume;
        if request.rerun {
            return Err(SequentialRunError::InvalidSession);
        }
        let validated = self.prepare(request, validation)?;
        let workflow_id = validated.workflow.definition.authored().id.clone();
        let now = runtime.clock.now();
        let mut snapshot = if resume {
            let snapshot = runtime.store.load(&session_id)?;
            if snapshot.workflow_id != workflow_id
                || !matches!(
                    snapshot.status,
                    SessionStatus::Running | SessionStatus::Suspended
                )
            {
                return Err(SequentialRunError::InvalidSession);
            }
            snapshot
        } else {
            match runtime.store.load(&session_id) {
                Ok(_) => return Err(SequentialRunError::SessionExists),
                Err(StoreError::NotFound) => (),
                Err(error) => return Err(error.into()),
            }
            let snapshot = SessionSnapshot {
                session_id: session_id.clone(),
                root_session_id: session_id,
                parent_session_id: None,
                workflow_id,
                status: SessionStatus::Created,
                failure_kind: None,
                current_step_id: validated.workflow.steps.first().map(|s| s.step.id.clone()),
                created_at: now,
                updated_at: now,
                executions: Vec::new(),
                messages: Vec::new(),
                variables: Value::Object(Default::default()),
                recovery_lineage: None,
                metadata: Value::Object(Default::default()),
            };
            runtime.store.save(&snapshot)?;
            snapshot
        };
        snapshot.status = SessionStatus::Running;
        snapshot.updated_at = runtime.clock.now();
        runtime.store.save(&snapshot)?;
        let recovery_count = snapshot
            .executions
            .iter()
            .filter(|execution| crate::stall::resume::settlement(execution).is_some())
            .count();
        let mut charged = u64::try_from(snapshot.executions.len().saturating_sub(recovery_count))
            .unwrap_or(u64::MAX);
        loop {
            if runtime.cancel.is_cancelled() {
                snapshot.status = SessionStatus::Cancelled;
                snapshot.failure_kind = Some(FailureKind::Cancelled);
                break;
            }
            let Some(step_id) = snapshot.current_step_id.clone() else {
                snapshot.status = SessionStatus::Completed;
                break;
            };
            let step = validated
                .workflow
                .steps
                .iter()
                .find(|step| step.step.id == step_id)
                .ok_or(SequentialRunError::MissingStep)?;
            let running = snapshot.executions.iter().rposition(|execution| {
                execution.step_id == step_id && execution.status == ExecutionStatus::Running
            });
            let pending_rerun =
                match crate::stall::resume::select_resume_action(&snapshot.executions, &step_id) {
                    crate::stall::resume::ResumeAction::PendingReplacement {
                        execution,
                        settlement: crate::stall::resume::Settlement::Rerun { restart_index },
                    } => Some((execution.execution_id.clone(), restart_index)),
                    crate::stall::resume::ResumeAction::PendingReplacement {
                        settlement: crate::stall::resume::Settlement::Handover { .. },
                        ..
                    } => return Err(SequentialRunError::AmbiguousAttempt),
                    _ => None,
                };
            let execution_index = if let Some(index) = running {
                if snapshot.executions[index].accepted_output.is_none()
                    || snapshot.executions[index]
                        .pending_route_publication()
                        .is_none()
                {
                    return Err(SequentialRunError::AmbiguousAttempt);
                }
                index
            } else {
                if pending_rerun.is_none() && charged >= validated.budget.maximum {
                    snapshot.status = SessionStatus::Failed;
                    snapshot.failure_kind = Some(FailureKind::MaxStepsExceeded);
                    break;
                }
                if pending_rerun.is_none() {
                    charged += 1;
                }
                let execution_id = ExecutionId::new(uuid::Uuid::new_v4().to_string())
                    .map_err(|_| SequentialRunError::InvalidSession)?;
                let execution = StepExecution {
                    execution_id: execution_id.clone(),
                    step_id: step.step.id.clone(),
                    node_id: step.step.node_id.clone(),
                    attempt: 1,
                    status: ExecutionStatus::Running,
                    failure_kind: None,
                    failure_reason: None,
                    input_snapshot: pending_rerun.as_ref().map_or(Value::Null, |(previous, restart)| {
                        serde_json::json!({"stallRecovery": {"action": "rerun", "restartIndex": restart, "previousExecutionId": previous.as_str()}})
                    }),
                    accepted_output: None,
                    output_digest: None,
                    started_at: runtime.clock.now(),
                    completed_at: None,
                    tokens: 0,
                    cost: 0,
                    duration_ms: 0,
                    backend: None,
                    metadata: Value::Object(Default::default()),
                };
                snapshot.executions.push(execution);
                runtime.store.save(&snapshot)?;
                let result = runtime
                    .driver
                    .execute_and_validate(
                        step,
                        &snapshot,
                        &execution_id,
                        runtime.cancel.child_token(),
                    )
                    .await;
                // Receipts may have updated the durable execution during dispatch.
                snapshot = runtime.store.load(&snapshot.session_id)?;
                let index = snapshot
                    .executions
                    .iter()
                    .position(|execution| execution.execution_id == execution_id)
                    .ok_or(SequentialRunError::InvalidSession)?;
                if runtime.cancel.is_cancelled() {
                    snapshot.executions[index].status = ExecutionStatus::Cancelled;
                    snapshot.executions[index].failure_kind = Some(FailureKind::Cancelled);
                    snapshot.executions[index].completed_at = Some(runtime.clock.now());
                    snapshot.status = SessionStatus::Cancelled;
                    snapshot.failure_kind = Some(FailureKind::Cancelled);
                    snapshot.updated_at = runtime.clock.now();
                    runtime.store.save(&snapshot)?;
                    for observer in runtime.observers {
                        observer.on_end(&RunEvent::SessionCompleted);
                    }
                    return Ok(snapshot);
                }
                let staged = match result {
                    Ok(staged) => staged,
                    Err(error) => {
                        snapshot.executions[index].status = ExecutionStatus::Failed;
                        snapshot.executions[index].failure_kind = Some(error.kind.clone());
                        snapshot.executions[index].completed_at = Some(runtime.clock.now());
                        if error.kind == FailureKind::Stalled
                            && let Some(restart) = error.rerun_restart
                        {
                            snapshot.executions[index].failure_reason = Some(format!(
                                "stall_recovery:rerun:restart={restart}; attempt stalled; triggering rerun"
                            ));
                            snapshot.updated_at = runtime.clock.now();
                            runtime.store.save(&snapshot)?;
                            continue;
                        }
                        snapshot.executions[index].failure_reason = Some(error.message.clone());
                        snapshot.status = SessionStatus::Failed;
                        snapshot.failure_kind = Some(error.kind.clone());
                        snapshot.updated_at = runtime.clock.now();
                        runtime.store.save(&snapshot)?;
                        for observer in runtime.observers {
                            observer.on_end(&RunEvent::SessionCompleted);
                        }
                        return Err(SequentialRunError::Step(error));
                    }
                };
                snapshot.executions[index].accepted_output = Some(staged.accepted_output);
                snapshot.executions[index]
                    .set_pending_route_publication(staged.pending_route_publication);
                runtime.store.save(&snapshot)?;
                index
            };
            let next = runtime
                .driver
                .publish(step, &snapshot, &snapshot.executions[execution_index])
                .map_err(SequentialRunError::Publication)?;
            if next.as_ref().is_some_and(|id| {
                !validated
                    .workflow
                    .steps
                    .iter()
                    .any(|step| &step.step.id == id)
            }) {
                return Err(SequentialRunError::MissingStep);
            }
            let execution = &mut snapshot.executions[execution_index];
            execution.status = ExecutionStatus::Completed;
            execution.completed_at = Some(runtime.clock.now());
            if let Some(metadata) = execution.metadata.as_object_mut() {
                metadata.remove("pendingRoutePublication");
            }
            snapshot.current_step_id = next;
            snapshot.updated_at = runtime.clock.now();
            runtime.store.save(&snapshot)?;
        }
        snapshot.updated_at = runtime.clock.now();
        runtime.store.save(&snapshot)?;
        for observer in runtime.observers {
            observer.on_end(&RunEvent::SessionCompleted);
        }
        Ok(snapshot)
    }
}

#[cfg(test)]
mod tests {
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
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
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
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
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
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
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
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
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
}
