//! Projection of Instagram read actions onto the reader CLI.

use std::collections::BTreeMap;

use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};

use crate::workflow_plugin::{WorkflowCommand, WorkflowCommandRequest};

const MAX_BYTES: usize = 8_000_000;
const OPTIONS: &[&str] = &[
    "account-id",
    "media-id",
    "comment-id",
    "metric",
    "period",
    "query",
    "hashtag-id",
    "url",
    "catalog-id",
    "product-id",
    "recipient-igsid",
    "conversation-id",
    "message-id",
    "instagram-scoped-user-id",
    "limit",
    "after",
    "username",
    "max-width",
    "comments-limit",
    "comments-after",
    "hide-caption",
    "omit-script",
];

/// Translates an authored read action to the official Instagram reader interface.
pub struct InstagramWorkflowCommand;

fn invalid() -> AdapterError {
    AdapterError("invalid Instagram workflow request".into())
}
fn read_action(target: &AuthorizedPluginTarget) -> bool {
    matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, .. } if package_id == "instagram" && action_name == "read")
}

impl WorkflowCommand for InstagramWorkflowCommand {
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
        if config
            .keys()
            .any(|key| key != "operation" && key != "version")
            || config.get("version").is_some_and(|v| v != "1")
        {
            return Err(invalid());
        }
        let operation = config
            .get("operation")
            .and_then(Value::as_str)
            .ok_or_else(invalid)?;
        let command: Vec<String> = operation.split('.').map(str::to_owned).collect();
        let input = request.input.as_object().ok_or_else(invalid)?;
        let mut options = BTreeMap::new();
        for key in OPTIONS {
            if let Some(value) = input.get(*key) {
                let value = value
                    .as_str()
                    .filter(|s| {
                        !s.is_empty() && s.len() <= 8192 && !s.chars().any(char::is_control)
                    })
                    .ok_or_else(invalid)?;
                options.insert((*key).to_owned(), value.to_owned());
            }
        }
        // The reader validates the operation and provider-specific options.
        let mut arguments = command;
        for (key, value) in options {
            arguments.push(format!("--{key}"));
            if matches!(key.as_str(), "hide-caption" | "omit-script") {
                if value != "true" {
                    return Err(invalid());
                }
            } else {
                arguments.push(value);
            }
        }
        Ok(WorkflowCommandRequest {
            arguments,
            stdin: None,
        })
    }

    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        let invalid_output = || AdapterError("invalid Instagram workflow output".into());
        if !read_action(target) || stdout.len() > MAX_BYTES {
            return Err(invalid_output());
        }
        let envelope: Value = serde_json::from_slice(stdout).map_err(|_| invalid_output())?;
        let object = envelope.as_object().ok_or_else(invalid_output)?;
        if object.len() != 3
            || object.get("ok") != Some(&Value::Bool(true))
            || !object.contains_key("data")
            || !object.contains_key("paging")
        {
            return Err(invalid_output());
        }
        Ok(json!({"data": object["data"], "paging": object["paging"]}))
    }
}

/// Routes the Instagram read manifest action to the production translator and
/// delegates all other targets to the host's existing command port.
pub struct InstagramReadRouter(pub std::sync::Arc<dyn WorkflowCommand>);

impl WorkflowCommand for InstagramReadRouter {
    fn arguments(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        if read_action(target) {
            InstagramWorkflowCommand.arguments(target, request)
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
            InstagramWorkflowCommand.project(target, request, authored)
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
            InstagramWorkflowCommand.output(target, stdout)
        } else {
            self.0.output(target, stdout)
        }
    }
}
