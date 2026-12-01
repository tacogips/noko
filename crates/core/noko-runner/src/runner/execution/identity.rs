//! Issuance of provenance available from the active runner invocation.
use noko_session::{ExecutionId, ExecutionStatus, PluginExecutionIdentity, SessionSnapshot};
use noko_workflow::validate::ValidatedStep;
use std::num::NonZeroU32;

/// Proof issued only by the runner that created the current execution.
pub struct OwnedPluginExecution(PluginExecutionIdentity);
impl OwnedPluginExecution {
    /// Return the identity carried by this runner-owned proof.
    pub fn identity(&self) -> &PluginExecutionIdentity {
        &self.0
    }
}

pub(super) fn fresh(
    snapshot: &SessionSnapshot,
    step: &ValidatedStep,
    execution_id: &ExecutionId,
    replacement: bool,
) -> Option<OwnedPluginExecution> {
    let (current, previous) = snapshot.executions.split_last()?;
    if replacement
        || &current.execution_id != execution_id
        || current.step_id != step.step.id
        || current.status != ExecutionStatus::Running
        || current.attempt != 1
        || current.imported_from().is_some()
        || previous
            .iter()
            .rev()
            .find(|item| item.step_id == step.step.id)
            .is_some_and(|item| item.status != ExecutionStatus::Completed)
    {
        return None;
    }
    Some(OwnedPluginExecution(PluginExecutionIdentity {
        workflow_execution_id: snapshot.session_id.clone(),
        step_execution_id: execution_id.clone(),
        attempt: NonZeroU32::MIN,
        predecessors: Vec::new(),
    }))
}
