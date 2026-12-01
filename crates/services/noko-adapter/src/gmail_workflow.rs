//! Projection of the registered Gmail read action onto the reader CLI.

use std::sync::Arc;

use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};

use crate::workflow_plugin::{WorkflowCommand, WorkflowCommandRequest};

const MAX_OUTPUT_BYTES: usize = 1_000_000;

fn read_action(target: &AuthorizedPluginTarget) -> bool {
    matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, .. } if package_id == "gmail" && action_name == "read")
}
fn invalid() -> AdapterError {
    AdapterError("invalid Gmail workflow request".into())
}

/// Translates the Gmail message read operation into its reader command.
pub struct GmailWorkflowCommand;

impl WorkflowCommand for GmailWorkflowCommand {
    fn arguments(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Ok(self
            .project(target, request, PluginAuthoredContext::default())?
            .arguments)
    }

    fn project(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<WorkflowCommandRequest, AdapterError> {
        if !read_action(target)
            || authored.version.is_some_and(|v| v != "1")
            || !request.attachments.is_empty()
        {
            return Err(invalid());
        }
        let config = authored.config.ok_or_else(invalid)?;
        if config.keys().any(|k| k != "operation" && k != "version")
            || config.get("operation") != Some(&json!("message.get"))
            || config.get("version").is_some_and(|v| v != "1")
        {
            return Err(invalid());
        }
        let id = request
            .input
            .as_object()
            .and_then(|v| v.get("id"))
            .and_then(Value::as_str)
            .filter(|id| {
                !id.is_empty()
                    && id.len() <= 128
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
            .ok_or_else(invalid)?;
        Ok(WorkflowCommandRequest {
            arguments: vec!["message".into(), "get".into(), "--id".into(), id.into()],
            stdin: None,
        })
    }

    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        let error = || AdapterError("invalid Gmail workflow output".into());
        if !read_action(target) || stdout.len() > MAX_OUTPUT_BYTES {
            return Err(error());
        }
        let envelope: Value = serde_json::from_slice(stdout).map_err(|_| error())?;
        let object = envelope.as_object().ok_or_else(error)?;
        if object.len() != 2 || object.get("ok") != Some(&Value::Bool(true)) {
            return Err(error());
        }
        let data = object
            .get("data")
            .and_then(Value::as_object)
            .ok_or_else(error)?;
        let id = data.get("id").and_then(Value::as_str).ok_or_else(error)?;
        let thread_id = data
            .get("threadId")
            .and_then(Value::as_str)
            .ok_or_else(error)?;
        let snippet = data
            .get("snippet")
            .and_then(Value::as_str)
            .ok_or_else(error)?;
        Ok(json!({"data": {"id": id, "threadId": thread_id, "snippet": snippet}}))
    }
}

/// Routes only the registered Gmail read action to the Gmail translator.
pub struct GmailReadRouter(pub Arc<dyn WorkflowCommand>);
impl WorkflowCommand for GmailReadRouter {
    fn arguments(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        if read_action(target) {
            GmailWorkflowCommand.arguments(target, request)
        } else {
            self.0.arguments(target, request)
        }
    }
    fn project(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<WorkflowCommandRequest, AdapterError> {
        if read_action(target) {
            GmailWorkflowCommand.project(target, request, authored)
        } else {
            self.0.project(target, request, authored)
        }
    }
    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        if read_action(target) {
            GmailWorkflowCommand.output(target, stdout)
        } else {
            self.0.output(target, stdout)
        }
    }
}
