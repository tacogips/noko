//! Trusted, side-effect-free admission of external fanout callees.
#[path = "external_nested.rs"]
pub(crate) mod external_nested;

use crate::{
    preflight::{PreflightRequest, ValidatedRun},
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{
            CalleeLaunchLimits, GitAttemptFuture, OwnedPluginExecution, PublishedStepRoute,
            SequentialRun, SequentialRunError, StagedStepOutput, StepExecutionDriver, StepFailure,
            StepPublication, validate_timeout_routes,
        },
        fanout_support::{read_only_chain, read_only_detail, unsupported_local_fanout},
    },
};
use noko_session::{ExecutionId, FailureKind, SessionId, SessionSnapshot, StepExecution};
use noko_workflow::{
    fanout::FanoutDeclaration,
    model::{StepId, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow, ValidationContext},
};
use serde_json::Value;
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

pub struct CalleeRequest<'a> {
    pub caller_workflow_id: &'a WorkflowId,
    pub parent_session_id: Option<&'a SessionId>,
    pub callee_workflow_id: &'a WorkflowId,
}
pub struct CalleeDefinition {
    pub definition: WorkflowDefinition,
    pub payloads: NodePayloads,
    pub authority: String,
}
#[derive(Debug, thiserror::Error)]
pub enum CalleeResolutionError {
    #[error("unknown callee")]
    Unknown,
    #[error("unauthorized callee")]
    Unauthorized,
    #[error("invalid callee: {0}")]
    Invalid(String),
    #[error("callee driver: {0}")]
    Driver(String),
}
/// Permanent admission failures that require fencing an already pinned wave.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum CalleeAdmissionError {
    #[error("external_callee_drift")]
    Drift,
    #[error("external_callee_unknown")]
    Unknown,
    #[error("external_callee_unauthorized")]
    Unauthorized,
}
impl CalleeAdmissionError {
    pub(crate) fn recovery_reason(self) -> &'static str {
        match self {
            Self::Drift => "external_callee_drift",
            Self::Unknown => "external_callee_unknown",
            Self::Unauthorized => "external_callee_unauthorized",
        }
    }
}
fn resolution_error(error: CalleeResolutionError) -> SequentialRunError {
    match error {
        CalleeResolutionError::Unknown => CalleeAdmissionError::Unknown.into(),
        CalleeResolutionError::Unauthorized => CalleeAdmissionError::Unauthorized.into(),
        CalleeResolutionError::Invalid(_) => blocked("external_callee_invalid"),
        CalleeResolutionError::Driver(_) => blocked("external_callee_driver"),
    }
}
pub trait ExternalCalleeResolver: Send + Sync {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError>;
    fn validation_context(&self) -> ValidationContext<'_>;
    fn driver(
        &self,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError>;
    /// Select a driver for the complete pinned identity. Implementations which
    /// pre-admit drivers should override this to enforce the identity binding.
    fn driver_for_pin(
        &self,
        _pin: &noko_session::PinnedCallee,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        self.driver(run, payloads)
    }
}
pub struct ResolvedCallee {
    pub pin: noko_session::PinnedCallee,
    pub run: ValidatedRun,
    pub payloads: NodePayloads,
    pub history: (Value, Value),
    pub driver: Arc<dyn StepExecutionDriver>,
}
/// The declaration that stands for a `toWorkflowId` transition in the journal.
pub(crate) fn cross_workflow_declaration() -> FanoutDeclaration {
    FanoutDeclaration {
        group_id: Some(noko_session::CROSS_WORKFLOW_GROUP.into()),
        ..Default::default()
    }
}
pub fn callee_digest(def: &WorkflowDefinition, payloads: &NodePayloads) -> String {
    let mut pinned = serde_json::json!({"workflow": def.authored(), "payloads": payloads});
    normalize_snapshot_paths(&mut pinned);
    noko_session::dispatch_digest(&pinned)
}
/// An installed callee's scripts are captured into a freshly named snapshot
/// directory on every load, so that name cannot take part in the pin.
fn normalize_snapshot_paths(value: &mut serde_json::Value) {
    const PREFIX: &str = "noko-temporary-snapshot-";
    match value {
        serde_json::Value::String(text) if text.starts_with('/') && text.contains(PREFIX) => {
            let parts: Vec<_> = text
                .split('/')
                .map(|part| match part.strip_prefix(PREFIX) {
                    Some(name)
                        if name.len() == 32 && name.bytes().all(|b| b.is_ascii_hexdigit()) =>
                    {
                        PREFIX
                    }
                    _ => part,
                })
                .collect();
            *text = parts.join("/");
        }
        serde_json::Value::Array(items) => items.iter_mut().for_each(normalize_snapshot_paths),
        serde_json::Value::Object(map) => map.values_mut().for_each(normalize_snapshot_paths),
        _ => {}
    }
}
fn blocked(message: impl Into<String>) -> SequentialRunError {
    SequentialRunError::Step(StepFailure {
        kind: FailureKind::PolicyBlocked,
        message: message.into(),
        rerun_restart: None,
        teardown: None,
    })
}
#[allow(clippy::too_many_arguments)]
pub(crate) fn admit_callee(
    runner: &WorkflowRunner,
    resolver: &dyn ExternalCalleeResolver,
    caller: &WorkflowId,
    parent: Option<&SessionId>,
    decl: &FanoutDeclaration,
    cross_workflow: bool,
    callee_id: &WorkflowId,
    entry: &StepId,
    default_step_timeout_ms: Option<u64>,
    limits: CalleeLaunchLimits,
) -> Result<ResolvedCallee, SequentialRunError> {
    admit_callee_with_pin(
        runner,
        resolver,
        caller,
        parent,
        decl,
        cross_workflow,
        callee_id,
        entry,
        default_step_timeout_ms,
        limits,
        None,
    )
    .map_err(|error| match error {
        SequentialRunError::CalleeAdmission(reason) => blocked(reason.recovery_reason()),
        other => other,
    })
}
#[allow(clippy::too_many_arguments)]
fn admit_callee_with_pin(
    runner: &WorkflowRunner,
    resolver: &dyn ExternalCalleeResolver,
    caller: &WorkflowId,
    parent: Option<&SessionId>,
    decl: &FanoutDeclaration,
    cross_workflow: bool,
    callee_id: &WorkflowId,
    entry: &StepId,
    default_step_timeout_ms: Option<u64>,
    limits: CalleeLaunchLimits,
    expected_pin: Option<&noko_session::PinnedCallee>,
) -> Result<ResolvedCallee, SequentialRunError> {
    let callee = resolver
        .resolve(&CalleeRequest {
            caller_workflow_id: caller,
            parent_session_id: parent,
            callee_workflow_id: callee_id,
        })
        .map_err(resolution_error)?;
    if &callee.definition.authored().id != callee_id {
        return Err(if expected_pin.is_some() {
            CalleeAdmissionError::Drift.into()
        } else {
            blocked("external_callee_id_mismatch")
        });
    }
    let digest = callee_digest(&callee.definition, &callee.payloads);
    if expected_pin.is_some_and(|pin| {
        pin.workflow_id != *callee_id
            || pin.entry_step_id != *entry
            || pin.definition_digest != digest
            || pin.authority != callee.authority
    }) {
        return Err(CalleeAdmissionError::Drift.into());
    }
    let history = (
        serde_json::to_value(callee.definition.authored())
            .map_err(|_| blocked("external_callee_invalid"))?,
        serde_json::to_value(&callee.payloads).map_err(|_| blocked("external_callee_invalid"))?,
    );
    // Only a cross-workflow callee inherits the launch overrides.
    let limits = if cross_workflow {
        limits
    } else {
        CalleeLaunchLimits::default()
    };
    let max_loop_iterations = limits
        .max_loop_iterations
        .unwrap_or_else(|| callee.definition.effective_loop_limit());
    let run = runner
        .prepare(
            PreflightRequest {
                definition: callee.definition,
                payloads: &callee.payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps: limits.max_steps,
                max_loop_iterations,
                stall_recovery: None,
                // Every callee may call further workflows, as in Riela. A
                // declaration that needs a read-only proof still refuses a
                // callee with a call, below.
                supports_live_cross_workflow: true,
            },
            &resolver.validation_context(),
        )
        .map_err(|_| blocked("external_callee_preflight"))?;
    if !run.workflow.steps.iter().any(|step| &step.step.id == entry) {
        return Err(blocked("external_callee_missing_entry"));
    }
    let proof = read_only_chain(&run.workflow, &callee.payloads, entry, None);
    if let Some(reason) = unsupported_local_fanout(decl, proof.is_ok()) {
        let detail = read_only_detail(reason, &proof);
        return Err(blocked(format!("{reason}{detail}")));
    }
    let pin = noko_session::PinnedCallee {
        workflow_id: callee_id.clone(),
        definition_digest: digest,
        authority: callee.authority,
        entry_step_id: entry.clone(),
    };
    let driver = resolver
        .driver_for_pin(&pin, &run, &callee.payloads)
        .map_err(resolution_error)?;
    let payload_json = serde_json::to_value(&callee.payloads).ok();
    validate_timeout_routes(
        &run.workflow,
        payload_json.as_ref(),
        default_step_timeout_ms,
        &*driver,
    )?;
    Ok(ResolvedCallee {
        pin,
        run,
        payloads: callee.payloads,
        history,
        driver,
    })
}
#[allow(clippy::too_many_arguments)]
pub(crate) fn resolve_pinned(
    runner: &WorkflowRunner,
    resolver: &dyn ExternalCalleeResolver,
    pin: &noko_session::PinnedCallee,
    caller: &WorkflowId,
    parent: &SessionId,
    decl: &FanoutDeclaration,
    cross_workflow: bool,
    timeout: Option<u64>,
    limits: CalleeLaunchLimits,
) -> Result<ResolvedCallee, SequentialRunError> {
    let resolved = admit_callee_with_pin(
        runner,
        resolver,
        caller,
        Some(parent),
        decl,
        cross_workflow,
        &pin.workflow_id,
        &pin.entry_step_id,
        timeout,
        limits,
        Some(pin),
    )?;
    if resolved.pin != *pin {
        return Err(CalleeAdmissionError::Drift.into());
    }
    Ok(resolved)
}
pub(crate) fn admit_entry(
    runner: &WorkflowRunner,
    workflow: &ValidatedWorkflow,
    runtime: &SequentialRun<'_>,
) -> Result<(), SequentialRunError> {
    admit_launch_callees(
        runner,
        workflow,
        runtime.driver.external_callees(),
        runtime.default_step_timeout_ms,
    )
}

/// Run callee preflight, entry and timeout-route admission for every statically
/// reachable callee. It has no side effects, so a host calls it before it creates
/// a session; the runner repeats it before the first step.
pub fn admit_launch_callees(
    runner: &WorkflowRunner,
    workflow: &ValidatedWorkflow,
    resolver: Option<&dyn ExternalCalleeResolver>,
    timeout: Option<u64>,
) -> Result<(), SequentialRunError> {
    external_nested::admit_graph(runner, workflow, resolver, timeout)
}
pub struct WithExternalCallees<D> {
    pub inner: D,
    pub resolver: Arc<dyn ExternalCalleeResolver>,
}
impl<D: StepExecutionDriver> StepExecutionDriver for WithExternalCallees<D> {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.inner.end_session_run(session);
    }
    fn is_monitored_route(&self, step: &ValidatedStep) -> bool {
        self.inner.is_monitored_route(step)
    }
    fn is_native_route(&self, step: &ValidatedStep) -> bool {
        self.inner.is_native_route(step)
    }
    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.inner.fanout_workspace_root()
    }
    fn external_callees(&self) -> Option<&dyn ExternalCalleeResolver> {
        Some(&*self.resolver)
    }
    fn callee_launch_limits(&self) -> CalleeLaunchLimits {
        self.inner.callee_launch_limits()
    }
    fn max_fanout_concurrency(&self) -> usize {
        self.inner.max_fanout_concurrency()
    }
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        self.inner.history_input(step, snapshot)
    }
    fn requires_teardown_proof(&self) -> bool {
        self.inner.requires_teardown_proof()
    }
    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.inner.requires_step_teardown_proof(step)
    }
    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.inner.supports_step_timeout(step)
    }
    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        self.inner.supports_workflow_step_timeout(workflow, step)
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_and_validate(step, snapshot, execution_id, cancel)
    }
    fn execute_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_owned(step, snapshot, execution_id, cancel, owned)
    }
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
        claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_claimed_owned(step, snapshot, execution_id, cancel, owned, claim)
    }
    fn record_git_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<(), StepFailure> {
        self.inner
            .record_git_route(step, snapshot, execution_id, claim)
    }
    fn git_attempt_request(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, StepFailure> {
        self.inner.git_attempt_request(step, snapshot, execution_id)
    }
    fn execute_git_attempt<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        record: &'a noko_session::GitAttemptRecord,
        cancel: CancellationToken,
    ) -> GitAttemptFuture<'a> {
        self.inner
            .execute_git_attempt(step, snapshot, record, cancel)
    }
    fn execute_with_stall_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: Option<&'a dyn MonitoredOutput>,
        policy: &'a noko_workflow::model::policy::ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_with_stall_policy(step, snapshot, execution_id, cancel, output, policy)
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_with_publication(step, snapshot, execution_id, cancel, output)
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.inner.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.inner.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.inner.publish_step(step, snapshot, execution)
    }
}
/// Preserves the caller's resolver capability while running a pinned child.
pub(crate) struct BorrowedExternalCallees<'a> {
    pub inner: &'a dyn StepExecutionDriver,
    pub resolver: &'a dyn ExternalCalleeResolver,
    /// The caller's launch overrides, which a callee driver does not hold.
    pub limits: CalleeLaunchLimits,
}
impl StepExecutionDriver for BorrowedExternalCallees<'_> {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.inner.end_session_run(session);
    }
    fn callee_launch_limits(&self) -> CalleeLaunchLimits {
        self.limits
    }
    fn is_monitored_route(&self, step: &ValidatedStep) -> bool {
        self.inner.is_monitored_route(step)
    }
    fn is_native_route(&self, step: &ValidatedStep) -> bool {
        self.inner.is_native_route(step)
    }
    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.inner.fanout_workspace_root()
    }
    fn external_callees(&self) -> Option<&dyn ExternalCalleeResolver> {
        Some(self.resolver)
    }
    fn max_fanout_concurrency(&self) -> usize {
        self.inner.max_fanout_concurrency()
    }
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        self.inner.history_input(step, snapshot)
    }
    fn requires_teardown_proof(&self) -> bool {
        self.inner.requires_teardown_proof()
    }
    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.inner.requires_step_teardown_proof(step)
    }
    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.inner.supports_step_timeout(step)
    }
    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        self.inner.supports_workflow_step_timeout(workflow, step)
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_and_validate(step, snapshot, execution_id, cancel)
    }
    fn execute_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_owned(step, snapshot, execution_id, cancel, owned)
    }
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
        claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            record_callee_route(self.inner, step, snapshot, execution_id, claim)?;
            self.inner
                .execute_claimed_owned(step, snapshot, execution_id, cancel, owned, claim)
                .await
        })
    }
    fn record_git_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<(), StepFailure> {
        self.inner
            .record_git_route(step, snapshot, execution_id, claim)
    }
    fn git_attempt_request(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, StepFailure> {
        self.inner.git_attempt_request(step, snapshot, execution_id)
    }
    fn execute_git_attempt<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        record: &'a noko_session::GitAttemptRecord,
        cancel: CancellationToken,
    ) -> GitAttemptFuture<'a> {
        self.inner
            .execute_git_attempt(step, snapshot, record, cancel)
    }
    fn execute_with_stall_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: Option<&'a dyn MonitoredOutput>,
        policy: &'a noko_workflow::model::policy::ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_with_stall_policy(step, snapshot, execution_id, cancel, output, policy)
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.inner
            .execute_with_publication(step, snapshot, execution_id, cancel, output)
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.inner.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.inner.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.inner.publish_step(step, snapshot, execution)
    }
}
/// Bind a monitored attempt of a cross-workflow callee to its pinned definition,
/// so that recovery can authenticate the child history.
fn record_callee_route(
    driver: &dyn StepExecutionDriver,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    execution: &ExecutionId,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
) -> Result<(), StepFailure> {
    let Some(claim) = claim else {
        return Ok(());
    };
    if !noko_session::records_callee_route(&snapshot.metadata) || !driver.is_monitored_route(step) {
        return Ok(());
    }
    let unrecorded =
        || StepFailure::from("unable to record cross-workflow callee route".to_owned());
    let pins = external_nested::chain(snapshot).map_err(|_| unrecorded())?;
    let pin = pins.last().ok_or_else(unrecorded)?;
    claim
        .record_route(
            snapshot,
            execution,
            &noko_session::pinned_callee_route_identity(&pin.definition_digest),
        )
        .map_err(|_| unrecorded())
}
#[cfg(test)]
#[path = "external_tests.rs"]
mod tests;
