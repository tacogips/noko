//! Dispatch plugins using the exact preflight-authorized identity.

use noko_session::{
    Attachment, AttachmentProjector, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::validate::ValidatedStep;
use ring::digest::{Context, SHA256};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

/// Plugin dispatch rejected an unavailable or untrusted target.
#[derive(Debug, thiserror::Error)]
pub enum PluginDispatchError {
    #[error("plugin target is not authorized")]
    MissingTarget,
    #[error("plugin executor is unavailable")]
    MissingExecutor,
    #[error("plugin resolution failed: {0}")]
    Resolution(String),
    #[error("plugin resolver returned a different target")]
    TargetMismatch,
    #[error("attachment projection failed: {0}")]
    Projection(String),
    #[error("plugin execution failed: {0}")]
    Execution(String),
}

/// Create a deterministic operation ID from unambiguously framed components.
#[must_use]
pub fn operation_id(session_id: &str, execution_id: &str) -> String {
    let mut digest = Context::new(&SHA256);
    for value in [session_id, execution_id] {
        digest.update(&(value.len() as u64).to_be_bytes());
        digest.update(value.as_bytes());
    }
    let digest = digest.finish();
    let mut result = String::with_capacity(64);
    for byte in digest.as_ref() {
        use std::fmt::Write;
        let _ = write!(result, "{byte:02x}");
    }
    result
}

/// Inputs for executing a preflight-authorized plugin.
pub struct PluginDispatch<'a> {
    pub step: &'a ValidatedStep,
    pub resolver: Option<&'a dyn PluginResolver>,
    pub executor: Option<&'a dyn PluginExecutor>,
    pub projector: &'a (dyn AttachmentProjector + Sync),
    pub attachments: &'a [Attachment],
    pub session_id: &'a str,
    pub execution_id: &'a str,
    pub input: Value,
    pub cancel: CancellationToken,
}

/// Project attachments and pass the unchanged authorized target to the executor.
pub async fn execute_plugin(
    request: PluginDispatch<'_>,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_configured(request, PluginAuthoredContext::default()).await
}

pub(super) async fn execute_plugin_configured(
    request: PluginDispatch<'_>,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_inner(request, authored, None).await
}

pub(super) async fn execute_plugin_for_workflow<'a>(
    request: PluginDispatch<'a>,
    authored: PluginAuthoredContext<'a>,
    workflow_id: &'a noko_workflow::model::WorkflowId,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_inner(request, authored, Some(workflow_id)).await
}

async fn execute_plugin_inner<'a>(
    request: PluginDispatch<'a>,
    authored: PluginAuthoredContext<'a>,
    workflow_id: Option<&'a noko_workflow::model::WorkflowId>,
) -> Result<NodeOutcome, PluginDispatchError> {
    let target = request
        .step
        .plugin_target
        .as_ref()
        .ok_or(PluginDispatchError::MissingTarget)?;
    let executor = request
        .executor
        .ok_or(PluginDispatchError::MissingExecutor)?;
    if let Some(resolver) = request.resolver {
        let action = resolver
            .resolve(target)
            .map_err(|err| PluginDispatchError::Resolution(err.to_string()))?;
        if &action.target != target {
            return Err(PluginDispatchError::TargetMismatch);
        }
    }
    let attachments = request
        .attachments
        .iter()
        .map(|item| {
            request
                .projector
                .project(item)
                .map_err(|err| PluginDispatchError::Projection(err.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let execution = PluginExecutionRequest {
        operation_id: operation_id(request.session_id, request.execution_id),
        input: request.input,
        attachments,
        cancel: request.cancel,
    };
    let result = if let Some(workflow_id) = workflow_id {
        executor
            .execute_for_workflow(target, &execution, authored, workflow_id)
            .await
    } else {
        executor
            .execute_authored(target, &execution, authored)
            .await
    };
    result.map_err(|err| PluginDispatchError::Execution(err.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn operation_ids_are_stable_and_unambiguously_framed() {
        assert_eq!(operation_id("ab", "c"), operation_id("ab", "c"));
        assert_ne!(operation_id("ab", "c"), operation_id("a", "bc"));
        assert_eq!(operation_id("s", "e").len(), 64);
    }
}
