//! Sequential session orchestration over injected execution and publication hooks.

use std::{future::Future, pin::Pin, sync::Arc};

use noko_clock::Clock;
use noko_session::{
    CommunicationId, ExecutionId, ExecutionStatus, FailureKind, MessageDeliveryKind,
    MessageLifecycleStatus, RunEndObserver, RunEvent, SessionId, SessionSnapshot, SessionStatus,
    SessionStore, StepExecution, StoreError, WorkflowMessage,
};
use noko_workflow::{
    model::{StepId, TransitionLabel},
    validate::{ValidatedStep, ValidationContext},
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{RunnerPreparationError, WorkflowRunner, dispatch::MonitoredOutput};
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

/// Selected route reported by the trusted output publisher.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PublishedStepRoute {
    pub next_step_id: Option<StepId>,
    pub transition_label: Option<TransitionLabel>,
}

/// A committed route and the runner-owned local delivery it authorizes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StepPublication {
    pub route: PublishedStepRoute,
    pub deliver_accepted_output: bool,
    /// Present only when a trusted publisher accepted a declared review gate.
    pub accepted_review: Option<noko_session::AcceptedReviewReceipt>,
}

/// Host-owned dispatch, validation and publication seam. Implementations must validate
/// output before returning it from `execute_and_validate` and make publication idempotent.
pub trait StepExecutionDriver: Send + Sync {
    /// Exact input consumed by this driver, including its ordered inbox; absent when unknown.
    fn history_input(&self, _step: &ValidatedStep, _snapshot: &SessionSnapshot) -> Option<Value> {
        None
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>;
    /// Execute with a caller's publication policy when the driver can preserve raw output.
    fn execute_with_publication<'a>(
        &'a self,
        _step: &'a ValidatedStep,
        _snapshot: &'a SessionSnapshot,
        _execution_id: &'a ExecutionId,
        _cancel: CancellationToken,
        _output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async {
            Err(StepFailure {
                kind: FailureKind::PolicyBlocked,
                message: "monitored driver cannot bind local publication".into(),
                rerun_restart: None,
            })
        })
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String>;

    /// Publish the staged output and return its actual selected route. On replay,
    /// return the same choice from the idempotent publication receipt. The
    /// compatibility path preserves the legacy destination without a label.
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.publish(step, snapshot, execution)
            .map(|next_step_id| PublishedStepRoute {
                next_step_id,
                transition_label: None,
            })
    }

    /// Publish and describe any local delivery to be saved with the step completion.
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.publish_route(step, snapshot, execution)
            .map(|route| StepPublication {
                route,
                deliver_accepted_output: false,
                accepted_review: None,
            })
    }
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
        self.run_sequential_with_initial_state(
            request,
            validation,
            session_id,
            runtime,
            Value::Object(Default::default()),
            Value::Object(Default::default()),
        )
        .await
    }

    /// Execute with initial variables and host metadata persisted before dispatch.
    /// Existing persisted values are used on resume.
    pub async fn run_sequential_with_initial_state(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        variables: Value,
        metadata: Value,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            (variables, metadata),
            None,
        )
        .await
    }

    /// Execute with an explicit trusted review-publication capability.
    pub async fn run_sequential_published(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            (
                Value::Object(Default::default()),
                Value::Object(Default::default()),
            ),
            Some(publisher),
        )
        .await
    }

    /// Execute with initial state and an explicit trusted review-publication capability.
    pub async fn run_sequential_with_initial_state_published(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        initial: (Value, Value),
        publisher: &dyn noko_session::ReviewPublisher,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            initial,
            Some(publisher),
        )
        .await
    }

    async fn run_with_initial_state_inner(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        initial: (Value, Value),
        publisher: Option<&dyn noko_session::ReviewPublisher>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        let (variables, metadata) = initial;
        if !variables.is_object() || !metadata.is_object() {
            return Err(SequentialRunError::InvalidSession);
        }
        let resume = request.resume;
        if request.rerun {
            return Err(SequentialRunError::InvalidSession);
        }
        let workflow = serde_json::to_value(request.definition.authored()).ok();
        let payloads = serde_json::to_value(request.payloads).ok();
        let validated = self.prepare(request, validation)?;
        let workflow_id = validated.workflow.definition.authored().id.clone();
        let now = runtime.clock.now();
        let snapshot = if resume {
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
                variables,
                recovery_lineage: None,
                metadata,
            };
            runtime.store.save(&snapshot)?;
            snapshot
        };
        self.run_validated_snapshot(
            validated,
            snapshot,
            runtime,
            workflow.zip(payloads),
            publisher,
        )
        .await
    }

    /// Run an atomically admitted rerun destination through the validated loop.
    pub async fn run_sequential_rerun(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_rerun_inner(request, validation, snapshot, runtime, None)
            .await
    }
    /// Run an admitted rerun with an explicit trusted review-publication capability.
    pub async fn run_sequential_rerun_published(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_rerun_inner(request, validation, snapshot, runtime, Some(publisher))
            .await
    }
    async fn run_rerun_inner(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        publisher: Option<&dyn noko_session::ReviewPublisher>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        if !request.rerun
            || request.fresh
            || request.resume
            || snapshot.status != SessionStatus::Created
            || runtime.store.load(&snapshot.session_id)? != snapshot
        {
            return Err(SequentialRunError::InvalidSession);
        }
        let workflow = serde_json::to_value(request.definition.authored()).ok();
        let payloads = serde_json::to_value(request.payloads).ok();
        let validated = self.prepare(request, validation)?;
        if snapshot.workflow_id != validated.workflow.definition.authored().id
            || !validated
                .workflow
                .steps
                .iter()
                .any(|step| Some(&step.step.id) == snapshot.current_step_id.as_ref())
        {
            return Err(SequentialRunError::InvalidSession);
        }
        self.run_validated_snapshot(
            validated,
            snapshot,
            runtime,
            workflow.zip(payloads),
            publisher,
        )
        .await
    }

    pub(super) async fn run_validated_snapshot(
        &self,
        validated: crate::preflight::ValidatedRun,
        mut snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        history_context: Option<(Value, Value)>,
        publisher: Option<&dyn noko_session::ReviewPublisher>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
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
            let is_review = validated
                .workflow
                .definition
                .authored()
                .loop_metadata
                .iter()
                .flat_map(|metadata| &metadata.gates)
                .any(|gate| gate.step_id == step_id.as_str());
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
                if is_review
                    && !publisher
                        .ok_or_else(|| {
                            SequentialRunError::Publication("review publisher unavailable".into())
                        })?
                        .check_review_stage(&snapshot, &snapshot.executions[index].execution_id)?
                {
                    return Err(SequentialRunError::Publication(
                        "review stage is not publisher-owned".into(),
                    ));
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
                let mut execution = StepExecution {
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
                if let (Some((workflow, payloads)), Some(input)) = (
                    history_context.as_ref(),
                    runtime.driver.history_input(step, &snapshot),
                ) {
                    super::rerun::history::attach(
                        &mut execution.input_snapshot,
                        workflow,
                        payloads,
                        &input,
                        &snapshot.variables,
                    );
                }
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
                if is_review {
                    if let Some(publisher) = publisher {
                        publisher.save_review_stage(&snapshot, &execution_id)?;
                    } else {
                        runtime.store.save(&snapshot)?;
                        return Err(SequentialRunError::Publication(
                            "review publisher unavailable".into(),
                        ));
                    }
                } else {
                    runtime.store.save(&snapshot)?;
                }
                index
            };
            let publication = runtime
                .driver
                .publish_step(step, &snapshot, &snapshot.executions[execution_index])
                .map_err(SequentialRunError::Publication)?;
            let route = publication.route;
            if route.next_step_id.as_ref().is_some_and(|id| {
                !validated
                    .workflow
                    .steps
                    .iter()
                    .any(|step| &step.step.id == id)
            }) {
                return Err(SequentialRunError::MissingStep);
            }
            if publication.deliver_accepted_output {
                append_local_delivery(
                    &mut snapshot,
                    execution_index,
                    route.next_step_id.as_ref(),
                    runtime.clock.now(),
                )?;
            }
            let execution = &mut snapshot.executions[execution_index];
            execution.status = ExecutionStatus::Completed;
            execution.completed_at = Some(runtime.clock.now());
            if let Some(metadata) = execution.metadata.as_object_mut() {
                metadata.remove("pendingRoutePublication");
            }
            execution.set_selected_transition_label(route.transition_label.as_ref());
            snapshot.current_step_id = route.next_step_id;
            snapshot.updated_at = runtime.clock.now();
            if let Some(receipt) = publication.accepted_review.as_ref() {
                if snapshot.current_step_id.is_none() {
                    snapshot.status = SessionStatus::Completed;
                }
                publisher
                    .ok_or_else(|| {
                        SequentialRunError::Publication("review publisher unavailable".into())
                    })?
                    .save_published_review(
                        &snapshot,
                        &snapshot.executions[execution_index].execution_id,
                        receipt,
                    )?;
                if snapshot.status == SessionStatus::Completed {
                    snapshot = runtime.store.load(&snapshot.session_id)?;
                    for observer in runtime.observers {
                        observer.on_end(&RunEvent::SessionCompleted);
                    }
                    return Ok(snapshot);
                }
            } else {
                runtime.store.save(&snapshot)?;
            }
        }
        snapshot.updated_at = runtime.clock.now();
        runtime.store.save(&snapshot)?;
        for observer in runtime.observers {
            observer.on_end(&RunEvent::SessionCompleted);
        }
        Ok(snapshot)
    }
}

fn append_local_delivery(
    snapshot: &mut SessionSnapshot,
    execution_index: usize,
    next: Option<&StepId>,
    created_at: chrono::DateTime<chrono::Utc>,
) -> Result<(), SequentialRunError> {
    let invalid = || SequentialRunError::Publication("invalid local message delivery".into());
    let execution = &snapshot.executions[execution_index];
    let (Some(next), Some(payload)) = (next, execution.accepted_output.as_ref()) else {
        return Err(invalid());
    };
    let communication_id = CommunicationId::new(format!("local-route-{}", execution.execution_id))
        .map_err(|_| invalid())?;
    if let Some(existing) = snapshot
        .messages
        .iter()
        .find(|message| message.communication_id == communication_id)
    {
        if existing.from_step_id == execution.step_id
            && &existing.to_step_id == next
            && existing.source_step_execution_id == execution.execution_id
            && existing.delivery_kind == MessageDeliveryKind::Direct
            && &existing.payload == payload
        {
            return Ok(());
        }
        return Err(invalid());
    }
    let created_order = snapshot
        .messages
        .iter()
        .map(|message| message.created_order)
        .max()
        .unwrap_or(0)
        .checked_add(1)
        .ok_or_else(invalid)?;
    snapshot.messages.push(WorkflowMessage {
        communication_id,
        from_step_id: execution.step_id.clone(),
        to_step_id: next.clone(),
        source_step_execution_id: execution.execution_id.clone(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: payload.clone(),
        created_order,
        created_at,
    });
    Ok(())
}

#[cfg(test)]
mod tests;
