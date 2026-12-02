//! Sequential session orchestration over injected execution and publication hooks.
mod claimed_launch;
mod driver_contract;
mod entry;
mod entrypoints;
mod fanout_budget;
mod fanout_publication;
mod git_attempt;
mod git_predecessor;
mod identity;
mod local_fanout_rounds;
mod local_fanout_settlement;
pub use driver_contract::{GitAttemptFuture, StagedStepOutput, StepExecutionDriver, StepFailure};
pub use entry::{ENTRY_STEP_METADATA_KEY, resolve_entry_step};
pub use fanout_publication::{FanoutPublication, PublishedStepRoute, StepPublication};
pub use identity::OwnedPluginExecution;
mod support;
mod suspension;
use super::{RunnerPreparationError, WorkflowRunner};
use crate::preflight::PreflightRequest;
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
use std::sync::Arc;
pub use support::validate_timeout_routes;
use support::{append_local_delivery, cancel_claimed_race, effective_step_timeout};
use suspension::RunCapabilities;
pub use suspension::{ContinuationRun, InitialContinuation, SuspensionBoundary};
use tokio_util::sync::CancellationToken;
/// Dependencies for sequential orchestration; concrete execution remains injected.
pub struct SequentialRun<'a> {
    pub store: &'a dyn SessionStore,
    pub clock: Arc<dyn Clock>,
    pub driver: &'a dyn StepExecutionDriver,
    pub observers: &'a [Arc<dyn RunEndObserver>],
    pub cancel: CancellationToken,
    /// Admitted fallback applied only when the workflow does not specify a timeout.
    pub default_step_timeout_ms: Option<u64>,
}
/// Error returned while preparing or executing a session.
#[derive(Debug, thiserror::Error)]
pub enum SequentialRunError {
    #[error(transparent)]
    Preparation(#[from] RunnerPreparationError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    GitLineage(#[from] noko_session::GitLineageError),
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
    #[error("external callee drift")]
    ExternalCalleeDrift,
    #[error(transparent)]
    CalleeAdmission(#[from] crate::runner::fanout::external::CalleeAdmissionError),
}
impl WorkflowRunner {
    async fn run_with_initial_state_inner(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        initial: (Value, Value),
        capabilities: RunCapabilities<'_>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        let persistence = runtime.store.execution_persistence();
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
        validate_timeout_routes(
            &validated.workflow,
            payloads.as_ref(),
            runtime.default_step_timeout_ms,
            runtime.driver,
        )?;
        if !resume {
            crate::runner::fanout::external::admit_entry(self, &validated.workflow, runtime)?;
        }
        let workflow_id = validated.workflow.definition.authored().id.clone();
        let now = runtime.clock.now();
        let snapshot = if resume {
            let snapshot = runtime.store.load(&session_id)?;
            if snapshot.workflow_id == workflow_id
                && snapshot.status == SessionStatus::Completed
                && runtime.store.is_fanout_child(&snapshot)?
            {
                return Ok(snapshot);
            }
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
                current_step_id: resolve_entry_step(&validated.workflow, &metadata)?
                    .or_else(|| validated.workflow.steps.first().map(|s| s.step.id.clone())),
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
            capabilities,
            persistence,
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
        let persistence = runtime.store.execution_persistence();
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
        validate_timeout_routes(
            &validated.workflow,
            payloads.as_ref(),
            runtime.default_step_timeout_ms,
            runtime.driver,
        )?;
        crate::runner::fanout::external::admit_entry(self, &validated.workflow, runtime)?;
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
            RunCapabilities {
                publisher,
                ..Default::default()
            },
            persistence,
        )
        .await
    }
    fn run_validated_snapshot<'a>(
        &'a self,
        validated: crate::preflight::ValidatedRun,
        mut snapshot: SessionSnapshot,
        runtime: &'a SequentialRun<'a>,
        history_context: Option<(Value, Value)>,
        capabilities: RunCapabilities<'a>,
        persistence: noko_session::ExecutionPersistence,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<SessionSnapshot, SequentialRunError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            let RunCapabilities {
                publisher,
                claim,
                boundary,
                stop_before,
            } = capabilities;
            if let Some(cancelled) = fanout_budget::resume_budget(&mut snapshot, runtime, claim)? {
                return Ok(cancelled);
            }
            if let Some(cancelled) = support::start_running(&mut snapshot, runtime, claim)? {
                return Ok(cancelled);
            }
            let recovery_count = snapshot
                .executions
                .iter()
                .filter(|execution| crate::stall::resume::settlement(execution).is_some())
                .count();
            let mut charged =
                u64::try_from(snapshot.executions.len().saturating_sub(recovery_count))
                    .unwrap_or(u64::MAX);
            while snapshot.status != SessionStatus::Failed {
                if runtime.cancel.is_cancelled() {
                    snapshot.status = SessionStatus::Cancelled;
                    snapshot.failure_kind = Some(FailureKind::Cancelled);
                    break;
                }
                let Some(step_id) = snapshot.current_step_id.clone() else {
                    snapshot.status = SessionStatus::Completed;
                    break;
                };
                if stop_before == Some(&step_id) {
                    return Err(SequentialRunError::AmbiguousAttempt);
                }
                let step = validated
                    .workflow
                    .steps
                    .iter()
                    .find(|step| step.step.id == step_id)
                    .ok_or(SequentialRunError::MissingStep)?;
                let running = snapshot.executions.iter().rposition(|execution| {
                    execution.step_id == step_id && execution.status == ExecutionStatus::Running
                });
                if let Some(suspended) = suspension::at_boundary(
                    boundary,
                    &snapshot,
                    &step_id,
                    running.is_none(),
                    runtime,
                )? {
                    return Ok(suspended);
                }
                if runtime.cancel.is_cancelled() {
                    continue;
                }
                let is_review = validated
                    .workflow
                    .definition
                    .authored()
                    .loop_metadata
                    .iter()
                    .flat_map(|metadata| &metadata.gates)
                    .any(|gate| gate.step_id == step_id.as_str());
                let pending_rerun = match crate::stall::resume::select_resume_action(
                    &snapshot.executions,
                    &step_id,
                ) {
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
                if let Some(index) = running {
                    let execution = &snapshot.executions[index];
                    if execution.accepted_output.is_some()
                        != execution.pending_route_publication().is_some()
                    {
                        return Err(SequentialRunError::AmbiguousAttempt);
                    }
                }
                let staged_output = running.is_some_and(|index| {
                    snapshot.executions[index].accepted_output.is_some()
                        && snapshot.executions[index]
                            .pending_route_publication()
                            .is_some()
                });
                let execution_index = if staged_output {
                    let index = running.ok_or(SequentialRunError::InvalidSession)?;
                    if is_review
                        && !publisher
                            .ok_or_else(|| {
                                SequentialRunError::Publication(
                                    "review publisher unavailable".into(),
                                )
                            })?
                            .check_review_stage(
                                &snapshot,
                                &snapshot.executions[index].execution_id,
                            )?
                    {
                        return Err(SequentialRunError::Publication(
                            "review stage is not publisher-owned".into(),
                        ));
                    }
                    index
                } else {
                    if running.is_none()
                        && pending_rerun.is_none()
                        && charged
                            >= fanout_budget::effective_maximum(validated.budget.maximum, &snapshot)
                    {
                        let local_child = stop_before.is_some()
                            && claim
                                .map(|c| c.is_local_fanout_child(&snapshot))
                                .transpose()?
                                .unwrap_or(false);
                        fanout_budget::on_budget_exhausted(&mut snapshot, local_child);
                        break;
                    }
                    if running.is_none() && pending_rerun.is_none() {
                        charged += 1;
                    }
                    let execution_id = if let Some(index) = running {
                        snapshot.executions[index].execution_id.clone()
                    } else {
                        ExecutionId::new(uuid::Uuid::new_v4().to_string())
                            .map_err(|_| SequentialRunError::InvalidSession)?
                    };
                    if running.is_none() {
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
                        let before_attempt = snapshot.clone();
                        snapshot.executions.push(execution);
                        if let Some(claim) = claim {
                            match claim.transfer_claimed(&before_attempt, &snapshot, &execution_id)
                            {
                                Err(StoreError::CancellationPending)
                                    if runtime.cancel.is_cancelled() =>
                                {
                                    snapshot = before_attempt;
                                    continue;
                                }
                                result => result?,
                            }
                        } else {
                            runtime.store.save(&snapshot)?;
                        }
                    }
                    let timeout = effective_step_timeout(
                        step,
                        &validated.workflow,
                        runtime.default_step_timeout_ms,
                        history_context.as_ref().map(|(_, payloads)| payloads),
                    );
                    let git_request = runtime
                        .driver
                        .git_attempt_request(step, &snapshot, &execution_id)
                        .map_err(SequentialRunError::Step)?;
                    let git_request =
                        git_attempt::validate(step, &snapshot, &execution_id, git_request)?;
                    if git_request.is_some()
                        && timeout.is_some()
                        && !runtime.driver.supports_step_timeout(step)
                    {
                        return Err(SequentialRunError::Step(StepFailure {
                            kind: FailureKind::PolicyBlocked,
                            message: "step timeout requires a verified cancellation contract"
                                .into(),
                            rerun_restart: None,
                            teardown: None,
                        }));
                    }
                    let git_store = runtime.store.git_finalization_store();
                    let git_record = if let Some(request) = git_request {
                        if claim.is_some() && running.is_none() {
                            return Err(noko_session::GitLineageError::Unsupported.into());
                        }
                        let store = git_store.ok_or(noko_session::GitLineageError::Unsupported)?;
                        let mut record = if running.is_some() {
                            store.git_attempt_for_reentry(&request)?
                        } else {
                            store.stage_git_attempt(&request)?
                        };
                        if record.binding != request {
                            return Err(noko_session::GitLineageError::InvocationConflict.into());
                        }
                        record.commit_predecessor =
                            git_predecessor::read(store, &snapshot, &record, claim.is_some());
                        Some(record)
                    } else {
                        None
                    };
                    if running.is_some() && git_record.is_none() {
                        return Err(SequentialRunError::AmbiguousAttempt);
                    }
                    if git_record.is_none()
                        && claim.is_none()
                        && persistence == noko_session::ExecutionPersistence::Durable
                        && runtime.driver.requires_step_teardown_proof(step)
                    {
                        runtime
                            .store
                            .reserve_attempt_proof(&snapshot.session_id, &execution_id)?;
                    }
                    let result = if timeout.is_some() && !runtime.driver.supports_step_timeout(step)
                    {
                        Err(StepFailure {
                            kind: FailureKind::PolicyBlocked,
                            message: "step timeout requires a verified cancellation contract"
                                .into(),
                            rerun_restart: None,
                            teardown: None,
                        })
                    } else {
                        let cancel = runtime.cancel.child_token();
                        let owned = identity::fresh(
                            &snapshot,
                            step,
                            &execution_id,
                            pending_rerun.is_some(),
                        );
                        let operation = async {
                            if let Some(record) = git_record.as_ref() {
                                runtime
                                    .driver
                                    .execute_git_attempt(step, &snapshot, record, cancel.clone())
                                    .await
                                    .map(|(output, disposition)| (output, Some(disposition)))
                            } else {
                                runtime
                                    .driver
                                    .execute_claimed_owned(
                                        step,
                                        &snapshot,
                                        &execution_id,
                                        cancel.clone(),
                                        owned.as_ref(),
                                        claim,
                                    )
                                    .await
                                    .map(|output| (output, None))
                            }
                        };
                        tokio::pin!(operation);
                        if let Some(ms) = timeout {
                            tokio::select! {
                                biased;
                                result = &mut operation => result,
                                () = runtime.clock.sleep(std::time::Duration::from_millis(ms)) => {
                                    cancel.cancel();
                                    match operation.await {
                                        Err(failure) if runtime.driver.requires_step_teardown_proof(step) && failure.teardown == Some(crate::attempt::TeardownResult::Unverified) => Err(failure),
                                        Ok(_) => Err(StepFailure { kind: FailureKind::NodeTimeout, message: "step deadline exceeded".into(), rerun_restart: None, teardown: Some(crate::attempt::TeardownResult::Verified) }),
                                        Err(StepFailure { kind: FailureKind::Cancelled, teardown, .. }) =>
                                            Err(StepFailure { kind: FailureKind::NodeTimeout, message: "step deadline exceeded".into(), rerun_restart: None, teardown }),
                                        Err(failure) => Err(failure),
                                    }
                                }
                            }
                        } else {
                            operation.await
                        }
                    };
                    let (result, git_failure_disposition) =
                        git_attempt::classify(result, running.is_some())?;
                    if git_record.is_some()
                        || (persistence == noko_session::ExecutionPersistence::Durable
                            && runtime.driver.requires_step_teardown_proof(step))
                    {
                        let proven = match &result {
                            Ok(_) => true,
                            Err(failure) => {
                                matches!(
                                    failure.teardown,
                                    Some(
                                        crate::attempt::TeardownResult::Verified
                                            | crate::attempt::TeardownResult::NotRequired
                                    )
                                )
                            }
                        };
                        if proven {
                            if git_record.is_none() && claim.is_none() {
                                runtime
                                    .store
                                    .settle_attempt_proof(&snapshot.session_id, &execution_id)?;
                            }
                        } else {
                            return Err(SequentialRunError::AmbiguousAttempt);
                        }
                    }
                    // Receipts may have updated the durable execution during dispatch.
                    snapshot = runtime.store.load(&snapshot.session_id)?;
                    let index = snapshot
                        .executions
                        .iter()
                        .position(|execution| execution.execution_id == execution_id)
                        .ok_or(SequentialRunError::InvalidSession)?;
                    let before_settlement = snapshot.clone();
                    if runtime.cancel.is_cancelled() {
                        support::mark_cancelled(&mut snapshot.executions[index]);
                        snapshot.executions[index].failure_kind = Some(FailureKind::Cancelled);
                        snapshot.executions[index].completed_at = Some(runtime.clock.now());
                        snapshot.status = SessionStatus::Cancelled;
                        snapshot.failure_kind = Some(FailureKind::Cancelled);
                        snapshot.updated_at = runtime.clock.now();
                        if git_record.is_none()
                            && let Some(claim) = claim
                        {
                            claim.settle_claimed(
                                &before_settlement,
                                &snapshot,
                                &execution_id,
                                false,
                            )?;
                            claim.publish_claimed(
                                &snapshot,
                                &snapshot,
                                &execution_id,
                                true,
                                None,
                            )?;
                        } else if let Some(record) = &git_record {
                            git_store
                                .ok_or(noko_session::GitLineageError::Unsupported)?
                                .settle_git_attempt(
                                    record,
                                    &before_settlement,
                                    &snapshot,
                                    git_failure_disposition
                                        .as_ref()
                                        .unwrap_or(&noko_session::GitDisposition::StoppedUnknown),
                                )?;
                            if let Some(claim) = claim {
                                claim.publish_claimed(
                                    &snapshot,
                                    &snapshot,
                                    &execution_id,
                                    true,
                                    None,
                                )?;
                            }
                        } else {
                            runtime.store.save(&snapshot)?;
                        }
                        support::notify_terminal(&snapshot, runtime);
                        return Ok(snapshot);
                    }
                    let (staged, git_disposition) = match result {
                        Ok(staged) => staged,
                        Err(error) => {
                            support::mark_failed(&mut snapshot.executions[index]);
                            snapshot.executions[index].failure_kind = Some(error.kind.clone());
                            snapshot.executions[index].completed_at = Some(runtime.clock.now());
                            if error.kind == FailureKind::Stalled
                                && let Some(restart) = error.rerun_restart
                            {
                                snapshot.executions[index].failure_reason = Some(format!(
                                    "stall_recovery:rerun:restart={restart}; attempt stalled; triggering rerun"
                                ));
                                snapshot.updated_at = runtime.clock.now();
                                if git_record.is_none()
                                    && let Some(claim) = claim
                                {
                                    match claim.settle_claimed(
                                        &before_settlement,
                                        &snapshot,
                                        &execution_id,
                                        false,
                                    ) {
                                        Err(StoreError::CancellationPending)
                                            if runtime.cancel.is_cancelled() =>
                                        {
                                            return cancel_claimed_race(
                                                claim,
                                                &before_settlement,
                                                &execution_id,
                                                false,
                                                runtime,
                                            );
                                        }
                                        result => result?,
                                    }
                                    match claim.publish_claimed(
                                        &snapshot,
                                        &snapshot,
                                        &execution_id,
                                        false,
                                        None,
                                    ) {
                                        Err(StoreError::CancellationPending)
                                            if runtime.cancel.is_cancelled() =>
                                        {
                                            return cancel_claimed_race(
                                                claim,
                                                &snapshot,
                                                &execution_id,
                                                true,
                                                runtime,
                                            );
                                        }
                                        result => result?,
                                    }
                                } else if let Some(record) = &git_record {
                                    git_store
                                        .ok_or(noko_session::GitLineageError::Unsupported)?
                                        .settle_git_attempt(
                                            record,
                                            &before_settlement,
                                            &snapshot,
                                            git_failure_disposition.as_ref().unwrap_or(
                                                &noko_session::GitDisposition::StoppedUnknown,
                                            ),
                                        )?;
                                    if let Some(claim) = claim {
                                        claim.publish_claimed(
                                            &snapshot,
                                            &snapshot,
                                            &execution_id,
                                            false,
                                            None,
                                        )?;
                                    }
                                } else {
                                    runtime.store.save(&snapshot)?;
                                }
                                continue;
                            }
                            snapshot.executions[index].failure_reason = Some(error.message.clone());
                            snapshot.status = SessionStatus::Failed;
                            snapshot.failure_kind = Some(error.kind.clone());
                            snapshot.updated_at = runtime.clock.now();
                            if git_record.is_none()
                                && let Some(claim) = claim
                            {
                                match claim.settle_claimed(
                                    &before_settlement,
                                    &snapshot,
                                    &execution_id,
                                    false,
                                ) {
                                    Err(StoreError::CancellationPending)
                                        if runtime.cancel.is_cancelled() =>
                                    {
                                        return cancel_claimed_race(
                                            claim,
                                            &before_settlement,
                                            &execution_id,
                                            false,
                                            runtime,
                                        );
                                    }
                                    result => result?,
                                }
                                match claim.publish_claimed(
                                    &snapshot,
                                    &snapshot,
                                    &execution_id,
                                    true,
                                    None,
                                ) {
                                    Err(StoreError::CancellationPending)
                                        if runtime.cancel.is_cancelled() =>
                                    {
                                        return cancel_claimed_race(
                                            claim,
                                            &snapshot,
                                            &execution_id,
                                            true,
                                            runtime,
                                        );
                                    }
                                    result => result?,
                                }
                            } else if let Some(record) = &git_record {
                                git_store
                                    .ok_or(noko_session::GitLineageError::Unsupported)?
                                    .settle_git_attempt(
                                        record,
                                        &before_settlement,
                                        &snapshot,
                                        git_failure_disposition.as_ref().unwrap_or(
                                            &noko_session::GitDisposition::StoppedUnknown,
                                        ),
                                    )?;
                                if let Some(claim) = claim {
                                    claim.publish_claimed(
                                        &snapshot,
                                        &snapshot,
                                        &execution_id,
                                        true,
                                        None,
                                    )?;
                                }
                            } else {
                                runtime.store.save(&snapshot)?;
                            }
                            support::notify_terminal(&snapshot, runtime);
                            return Err(SequentialRunError::Step(error));
                        }
                    };
                    support::stage_accepted_output(
                        &mut snapshot.executions[index],
                        staged.accepted_output,
                    );
                    snapshot.executions[index]
                        .set_pending_route_publication(staged.pending_route_publication);
                    if git_record.is_none()
                        && let Some(claim) = claim
                    {
                        match claim.settle_claimed(
                            &before_settlement,
                            &snapshot,
                            &execution_id,
                            is_review,
                        ) {
                            Err(StoreError::CancellationPending)
                                if runtime.cancel.is_cancelled() =>
                            {
                                return cancel_claimed_race(
                                    claim,
                                    &before_settlement,
                                    &execution_id,
                                    false,
                                    runtime,
                                );
                            }
                            result => result?,
                        }
                    } else if let Some(record) = &git_record {
                        let disposition = git_disposition
                            .as_ref()
                            .ok_or(noko_session::GitLineageError::Unresolved)?;
                        git_store
                            .ok_or(noko_session::GitLineageError::Unsupported)?
                            .settle_git_attempt(
                                record,
                                &before_settlement,
                                &snapshot,
                                disposition,
                            )?;
                    } else if is_review {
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
                let before_publication = snapshot.clone();
                let publication = runtime
                    .driver
                    .publish_step(step, &snapshot, &snapshot.executions[execution_index])
                    .map_err(SequentialRunError::Publication)?;
                let route = publication.route.clone();
                if route.next_step_id.as_ref().is_some_and(|id| {
                    !validated
                        .workflow
                        .steps
                        .iter()
                        .any(|step| &step.step.id == id)
                }) {
                    return Err(SequentialRunError::MissingStep);
                }
                match fanout_publication::publish(
                    self,
                    &validated,
                    history_context.as_ref(),
                    publisher,
                    stop_before,
                    persistence,
                    &publication,
                    &mut snapshot,
                    execution_index,
                    claim,
                    runtime,
                )
                .await?
                {
                    fanout_publication::FanoutOutcome::Advanced => continue,
                    fanout_publication::FanoutOutcome::Held => {
                        for observer in runtime.observers {
                            observer.on_end(&RunEvent::Handover);
                        }
                        return Ok(snapshot);
                    }
                    fanout_publication::FanoutOutcome::NotFanout => {}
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
                if let Some(claim) = claim {
                    if stop_before.is_some() && snapshot.current_step_id.as_ref() == stop_before {
                        snapshot.executions[execution_index]
                            .set_completes_root_without_output(true);
                        snapshot.status = SessionStatus::Completed;
                    } else if snapshot.current_step_id.is_none() {
                        snapshot.status = SessionStatus::Completed;
                    }
                    let execution_id = &snapshot.executions[execution_index].execution_id;
                    match claim.publish_claimed(
                        &before_publication,
                        &snapshot,
                        execution_id,
                        snapshot.status.is_terminal(),
                        publication.accepted_review.as_ref(),
                    ) {
                        Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                            return cancel_claimed_race(
                                claim,
                                &before_publication,
                                execution_id,
                                true,
                                runtime,
                            );
                        }
                        result => result?,
                    }
                    if snapshot.status.is_terminal() {
                        support::notify_terminal(&snapshot, runtime);
                        return Ok(snapshot);
                    }
                } else if let Some(receipt) = publication.accepted_review.as_ref() {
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
                        support::notify_terminal(&snapshot, runtime);
                        return Ok(snapshot);
                    }
                } else {
                    runtime.store.save(&snapshot)?;
                }
            }
            snapshot.updated_at = runtime.clock.now();
            if let Some(claim) = claim {
                let previous = runtime.store.load(&snapshot.session_id)?;
                match claim.release_claimed(&previous, &snapshot) {
                    Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                        snapshot = previous.clone();
                        snapshot.status = SessionStatus::Cancelled;
                        snapshot.failure_kind = Some(FailureKind::Cancelled);
                        snapshot.updated_at = runtime.clock.now();
                        claim.release_claimed(&previous, &snapshot)?;
                    }
                    result => result?,
                }
            } else {
                runtime.store.save(&snapshot)?;
            }
            if snapshot.status == SessionStatus::Suspended {
                for observer in runtime.observers {
                    observer.on_end(&RunEvent::Handover);
                }
            } else {
                support::notify_terminal(&snapshot, runtime);
            }
            Ok(snapshot)
        })
    }
}
#[cfg(test)]
mod tests;
