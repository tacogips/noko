//! Projection of the official web collector onto its fixed subprocess interface.

use std::{
    io::{self, Write},
    sync::Arc,
};

use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Map, Value};

use crate::workflow_plugin::{WorkflowCommand, WorkflowCommandRequest};

const MAX_BYTES: usize = 8_000_000;

fn collect_action(target: &AuthorizedPluginTarget) -> bool {
    matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, .. } if package_id == "web" && action_name == "collect")
}

fn invalid() -> AdapterError {
    AdapterError("invalid web collection request".into())
}

/// Maps the admitted web collect action to the collector's JSON stdin protocol.
pub struct WebCollectCommand;

impl WorkflowCommand for WebCollectCommand {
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
        if !collect_action(target)
            || authored.version.is_some_and(|v| v != "1")
            || !request.attachments.is_empty()
        {
            return Err(invalid());
        }
        let config = authored.config.ok_or_else(invalid)?;
        if config
            .keys()
            .any(|key| !matches!(key.as_str(), "version" | "action" | "options" | "context"))
            || config.get("version").is_some_and(|v| v != "1")
            || !config.get("options").is_some_and(Value::is_object)
            || config
                .get("action")
                .is_some_and(|v| !matches!(v.as_str(), Some("collect" | "compact-state")))
            || request
                .input
                .as_object()
                .is_none_or(|input| !input.is_empty())
        {
            return Err(invalid());
        }
        let mut payload = Map::new();
        for key in ["action", "options", "context"] {
            if let Some(value) = config.get(key) {
                payload.insert(key.into(), value.clone());
            }
        }
        let mut payload = Value::Object(payload);
        payload.sort_all_objects();
        let mut bytes = Limited(Vec::new());
        serde_json::to_writer(&mut bytes, &payload).map_err(|_| invalid())?;
        Ok(WorkflowCommandRequest {
            arguments: vec!["collect".into()],
            stdin: Some(bytes.0),
        })
    }

    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        let error = || AdapterError("invalid web collection output".into());
        if !collect_action(target) || stdout.len() > MAX_BYTES {
            return Err(error());
        }
        let value: Value = serde_json::from_slice(stdout).map_err(|_| error())?;
        if !matches!(
            value.get("kind").and_then(Value::as_str),
            Some("web-collection" | "web-collection-state")
        ) {
            return Err(error());
        }
        Ok(value)
    }
}

struct Limited(Vec<u8>);
impl Write for Limited {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() > MAX_BYTES.saturating_sub(self.0.len()) {
            return Err(io::Error::other("limit"));
        }
        self.0.extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Routes only the web collect manifest action to the collector translator.
pub struct WebCollectRouter(pub Arc<dyn WorkflowCommand>);
impl WorkflowCommand for WebCollectRouter {
    fn arguments(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        if collect_action(target) {
            WebCollectCommand.arguments(target, request)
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
        if collect_action(target) {
            WebCollectCommand.project(target, request, authored)
        } else {
            self.0.project(target, request, authored)
        }
    }
    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        if collect_action(target) {
            WebCollectCommand.output(target, stdout)
        } else {
            self.0.output(target, stdout)
        }
    }
}

#[cfg(test)]
mod ordering_tests {
    use super::*;

    #[test]
    fn web_collect_sorts_nested_wire_payload() {
        let target = AuthorizedPluginTarget::ManifestAction {
            package_id: "web".into(),
            action_name: "collect".into(),
            version: "0.1.0".into(),
            integrity_digest: "0".repeat(64),
        };
        let request = PluginExecutionRequest {
            operation_id: "op".into(),
            input: serde_json::json!({}),
            attachments: vec![],
            cancel: tokio_util::sync::CancellationToken::new(),
        };
        let config: Value = serde_json::from_str(
            r#"{"options":{"z":1,"a":{"z":2,"a":3}},"context":{"z":1,"a":2}}"#,
        )
        .unwrap();
        let result = WebCollectCommand
            .project(
                &target,
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: config.as_object(),
                },
            )
            .unwrap();
        assert_eq!(
            result.stdin.as_deref(),
            Some(&br#"{"context":{"a":2,"z":1},"options":{"a":{"a":3,"z":2},"z":1}}"#[..])
        );
    }
}
