//! Contracts for host-owned execution, validation and publication.
use super::{
    OwnedPluginExecution,
    fanout_publication::{PublishedStepRoute, StepPublication},
};
use crate::{runner::dispatch::MonitoredOutput, stall::replacement::StallReplacement};
use noko_session::{ExecutionId, FailureKind, SessionSnapshot, StepExecution};
use noko_workflow::{model::StepId, validate::ValidatedStep};
use serde_json::Value;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

/// Future carrying validated output and a private Git disposition.
pub type GitAttemptFuture<'a> = Pin<
    Box<
        dyn Future<Output = Result<(StagedStepOutput, noko_session::GitDisposition), StepFailure>>
            + Send
            + 'a,
    >,
>;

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
    /// Replacement for a verified, drained watchdog claim (rerun or handover).
    pub rerun_restart: Option<StallReplacement>,
    /// Trusted teardown assessment for an interrupted supervised attempt.
    pub teardown: Option<crate::attempt::TeardownResult>,
}
impl From<String> for StepFailure {
    fn from(message: String) -> Self {
        Self {
            kind: FailureKind::AdapterFailure,
            message,
            rerun_restart: None,
            teardown: None,
        }
    }
}
/// Host-owned dispatch, validation and publication seam. Implementations must validate
/// output before returning it from `execute_and_validate` and make publication idempotent.
pub trait StepExecutionDriver: Send + Sync {
    /// Trusted external callee resolution capability.
    fn external_callees(
        &self,
    ) -> Option<&dyn crate::runner::fanout::external::ExternalCalleeResolver> {
        None
    }

    /// Maximum simultaneous child runs; hosts may override the default bound of 16.
    /// The effective limit is pinned at publication as the minimum of this bound,
    /// the declared concurrency (defaulting to one), and the branch count. A zero
    /// host bound is treated as one. Changes to the host bound affect new waves only.
    fn max_fanout_concurrency(&self) -> usize {
        16
    }

    /// Exact input consumed by this driver, including its ordered inbox; absent when unknown.
    fn history_input(&self, _step: &ValidatedStep, _snapshot: &SessionSnapshot) -> Option<Value> {
        None
    }
    /// Whether this driver is bound to an authoritative durable attempt fence.
    /// Implementations must retain that fence whenever teardown is unverified.
    fn requires_teardown_proof(&self) -> bool {
        false
    }
    /// Whether this exact route requires a durable teardown fence.
    fn requires_step_teardown_proof(&self, _step: &ValidatedStep) -> bool {
        self.requires_teardown_proof()
    }
    /// Whether cancellation completion proves that this route has stopped.
    fn supports_step_timeout(&self, _step: &ValidatedStep) -> bool {
        false
    }
    /// Verify timeout support against the exact workflow being admitted.
    fn supports_workflow_step_timeout(
        &self,
        _workflow: &noko_workflow::validate::ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        self.supports_step_timeout(step)
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>;
    /// Execute with provenance issued by the runner, when it can authenticate it.
    fn execute_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        _owned: Option<&'a OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_and_validate(step, snapshot, execution_id, cancel)
    }
    /// Dispatch with the active session claim, including a child claim when applicable.
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a OwnedPluginExecution>,
        _claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_owned(step, snapshot, execution_id, cancel, owned)
    }
    /// Describe a Git route from trusted preflight configuration, if selected.
    fn git_attempt_request(
        &self,
        _step: &ValidatedStep,
        _snapshot: &SessionSnapshot,
        _execution_id: &ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, StepFailure> {
        Ok(None)
    }
    /// Dispatch a durably staged Git attempt through its private outcome channel.
    fn execute_git_attempt<'a>(
        &'a self,
        _step: &'a ValidatedStep,
        _snapshot: &'a SessionSnapshot,
        _record: &'a noko_session::GitAttemptRecord,
        _cancel: CancellationToken,
    ) -> GitAttemptFuture<'a> {
        Box::pin(async { Err(StepFailure::from("Git finalization unsupported".to_owned())) })
    }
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
                teardown: None,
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
                fanout: None,
            })
    }
}
