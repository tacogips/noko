//! Worker-model policy checked before an agent is dispatched.

use noko_workflow::{model::NodeRole, validate::ValidatedStep, validate::ValidatedWorkflow};

/// Denial of an agent worker whose authored model violates the process policy.
#[derive(Debug, thiserror::Error)]
#[error("process.requiredWorkerModel: step {step_id} model {actual}, required {required}")]
pub struct WorkerModelDenial {
    step_id: String,
    actual: String,
    required: String,
}

pub(super) fn check(
    workflow: &ValidatedWorkflow,
    step: &ValidatedStep,
) -> Result<(), WorkerModelDenial> {
    let Some(model) = step.agent_model.as_deref() else {
        return Ok(());
    };
    let authored = workflow.definition.authored();
    let Some(required) = authored
        .loop_metadata
        .as_ref()
        .and_then(|metadata| metadata.policies.process.required_worker_model.as_deref())
        .filter(|required| !required.is_empty())
    else {
        return Ok(());
    };
    if step.step.role != Some(NodeRole::Worker) {
        return Ok(());
    }
    if model == required {
        return Ok(());
    }
    Err(WorkerModelDenial {
        step_id: step.step.id.to_string(),
        actual: if model.is_empty() { "<empty>" } else { model }.to_owned(),
        required: required.to_owned(),
    })
}
