use super::SequentialRunError;
use noko_workflow::{model::StepId, validate::ValidatedWorkflow};
use serde_json::Value;

/// Metadata key selecting the initial workflow step for a fresh run.
pub const ENTRY_STEP_METADATA_KEY: &str = "_nokoEntryStep";

/// Resolve an optional metadata entry step against the validated workflow.
pub fn resolve_entry_step(
    workflow: &ValidatedWorkflow,
    metadata: &Value,
) -> Result<Option<StepId>, SequentialRunError> {
    let Some(value) = metadata.get(ENTRY_STEP_METADATA_KEY) else {
        return Ok(None);
    };
    let name = value.as_str().ok_or(SequentialRunError::InvalidSession)?;
    workflow
        .steps
        .iter()
        .find(|step| step.step.id.as_str() == name)
        .map(|step| Some(step.step.id.clone()))
        .ok_or(SequentialRunError::InvalidSession)
}
