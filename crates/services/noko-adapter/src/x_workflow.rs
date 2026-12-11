//! Projection of the canonical X reader workflow actions onto the pinned binary.

use std::io::{self, Write};

use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Map, Value};

use crate::workflow_plugin::{WorkflowCommand, WorkflowCommandRequest};

const MAX_BYTES: usize = 8_000_000;
const MAX_READ_INPUT_BYTES: usize = 8 * 1024 * 1024;
const READ_FIELDS: &[&str] = &[
    "operation",
    "queryTemplate",
    "arguments",
    "select",
    "selection",
    "providerFailure",
    "userCache",
    "usageCache",
    "usageScope",
];
const COLLECT_FIELDS: &[&str] = &[
    "options",
    "context",
    "userCache",
    "usageCache",
    "usageScope",
];
const DIGEST_FIELDS: &[&str] = &[
    "operation",
    "stateBackend",
    "stateFile",
    "stateStoreId",
    "stateScope",
    "stateKey",
    "kvRoot",
];
const DIGEST_INPUT: &[&str] = &[
    "nowIso",
    "stepId",
    "upstream",
    "workflowId",
    "workflowInput",
];

/// Maps the three X reader actions to their fixed command-line interface.
pub struct XWorkflowCommand;

fn invalid() -> AdapterError {
    AdapterError("invalid X workflow request".into())
}
fn invalid_output() -> AdapterError {
    AdapterError("invalid X workflow output".into())
}

fn action(target: &AuthorizedPluginTarget) -> Result<&str, AdapterError> {
    match target {
        AuthorizedPluginTarget::ManifestAction {
            package_id,
            action_name,
            ..
        } if package_id == "x" && matches!(action_name.as_str(), "read" | "collect" | "digest") => {
            Ok(action_name)
        }
        _ => Err(invalid()),
    }
}

impl WorkflowCommand for XWorkflowCommand {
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
        let action = action(target)?;
        if authored.version.is_some_and(|version| version != "1") || !request.attachments.is_empty()
        {
            return Err(invalid());
        }
        let allowed = match action {
            "read" => READ_FIELDS,
            "collect" => COLLECT_FIELDS,
            _ => DIGEST_FIELDS,
        };
        let mut config = Map::new();
        if let Some(authored) = authored.config {
            for (key, value) in authored {
                if key == "version" {
                    if value != "1" {
                        return Err(invalid());
                    }
                } else if !allowed.contains(&key.as_str()) {
                    return Err(invalid());
                }
                config.insert(key.clone(), value.clone());
            }
        }
        if let Some(version) = authored.version {
            if config.get("version").is_some_and(|v| v != version) {
                return Err(invalid());
            }
            config.insert("version".into(), Value::String(version.into()));
        }
        let input = request.input.as_object().ok_or_else(invalid)?;
        for (key, value) in input {
            if action != "digest"
                || !DIGEST_INPUT.contains(&key.as_str())
                || config.contains_key(key)
            {
                return Err(invalid());
            }
            config.insert(key.clone(), value.clone());
        }
        if action == "read" {
            let operation = config.get("operation");
            let template = config.get("queryTemplate");
            let nonempty = |value: &Value| value.as_str().is_some_and(|s| !s.trim().is_empty());
            match (operation, template) {
                (Some(operation), None) if nonempty(operation) => {}
                (None, Some(template))
                    if nonempty(template)
                        && !["arguments", "selection", "select"]
                            .iter()
                            .any(|key| config.contains_key(*key)) => {}
                _ => return Err(invalid()),
            }
        }
        if action == "collect" && !config.get("options").is_some_and(Value::is_object) {
            return Err(invalid());
        }
        if action == "digest" {
            let operation = config
                .get("operation")
                .and_then(Value::as_str)
                .ok_or_else(invalid)?;
            if !matches!(
                operation,
                "read-state"
                    | "normalize-fetched-posts"
                    | "validate-summary-output"
                    | "persist-state"
                    | "no-digest-output"
            ) {
                return Err(invalid());
            }
            if !matches!(operation, "read-state" | "persist-state")
                && config.keys().any(|k| {
                    matches!(
                        k.as_str(),
                        "workflowInput"
                            | "stateBackend"
                            | "stateFile"
                            | "stateStoreId"
                            | "stateScope"
                            | "stateKey"
                            | "kvRoot"
                    )
                })
            {
                return Err(invalid());
            }
        }
        if action == "digest" {
            if let Some(input) = config.get("workflowInput") {
                let input = input.as_object().ok_or_else(invalid)?;
                for (key, value) in input {
                    if key != "accountUsername" && !DIGEST_FIELDS[1..].contains(&key.as_str()) {
                        return Err(invalid());
                    }
                    if !value
                        .as_str()
                        .is_some_and(|s| !s.chars().any(char::is_control))
                    {
                        return Err(invalid());
                    }
                }
                fn nonempty(value: &Value) -> Option<&str> {
                    value.as_str().filter(|text| !text.is_empty())
                }
                if let Some(authored_file) = config.get("stateFile").and_then(nonempty)
                    && (input
                        .get("stateFile")
                        .and_then(nonempty)
                        .is_some_and(|file| file != authored_file)
                        || (config.get("stateBackend").and_then(nonempty).is_none()
                            && input
                                .get("stateBackend")
                                .and_then(nonempty)
                                .is_some_and(|backend| backend != "file")))
                {
                    return Err(invalid());
                }
            }
            for key in &DIGEST_FIELDS[1..] {
                if config.get(*key).is_some_and(|value| {
                    !value
                        .as_str()
                        .is_some_and(|s| !s.chars().any(char::is_control))
                }) {
                    return Err(invalid());
                }
            }
            if config
                .get("upstream")
                .is_some_and(|value| !value.is_array())
            {
                return Err(invalid());
            }
        }
        let mut config = Value::Object(config);
        config.sort_all_objects();
        let mut bytes = Limited(
            Vec::new(),
            if action == "read" {
                MAX_READ_INPUT_BYTES
            } else {
                MAX_BYTES
            },
        );
        serde_json::to_writer(&mut bytes, &config).map_err(|_| invalid())?;
        let arguments = if action == "digest" {
            vec!["digest", "--json"]
        } else {
            vec![
                if action == "read" {
                    "sdk-query"
                } else {
                    "collect"
                },
                "--json",
                "--timeout-ms",
                "30000",
                "--retry",
                "0",
            ]
        }
        .into_iter()
        .map(str::to_owned)
        .collect();
        Ok(WorkflowCommandRequest {
            arguments,
            stdin: Some(bytes.0),
        })
    }

    fn output(
        &self,
        target: &AuthorizedPluginTarget,
        stdout: &[u8],
    ) -> Result<Value, AdapterError> {
        let action = action(target).map_err(|_| invalid_output())?;
        if stdout.len() > MAX_BYTES {
            return Err(invalid_output());
        }
        let data = parse_envelope(stdout).ok_or_else(invalid_output)?;
        if action == "read" {
            Ok(serde_json::json!({"xGateway": {"data": data}}))
        } else {
            Ok(data)
        }
    }
}

struct Limited(Vec<u8>, usize);
impl Write for Limited {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() > self.1.saturating_sub(self.0.len()) {
            return Err(io::Error::other("limit"));
        }
        self.0.extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

// Parse members independently so duplicate envelope fields cannot be hidden by a map.
fn parse_envelope(mut bytes: &[u8]) -> Option<Value> {
    fn trim(bytes: &[u8]) -> &[u8] {
        let offset = bytes
            .iter()
            .take_while(|byte| matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
            .count();
        &bytes[offset..]
    }
    fn take_value(bytes: &mut &[u8]) -> Option<Value> {
        *bytes = trim(bytes);
        let mut iter = serde_json::Deserializer::from_slice(bytes).into_iter::<Value>();
        let value = iter.next()?.ok()?;
        *bytes = &bytes[iter.byte_offset()..];
        Some(value)
    }
    bytes = trim(bytes).strip_prefix(b"{")?;
    let mut ok = false;
    let mut data = None;
    for index in 0..2 {
        bytes = trim(bytes);
        if index != 0 {
            bytes = trim(bytes.strip_prefix(b",")?);
        }
        let key = take_value(&mut bytes)?;
        bytes = trim(bytes).strip_prefix(b":")?;
        let value = take_value(&mut bytes)?;
        match key.as_str()? {
            "ok" if !ok && value == Value::Bool(true) => ok = true,
            "data" if data.is_none() => data = Some(value),
            _ => return None,
        }
    }
    if !ok || !trim(trim(bytes).strip_prefix(b"}")?).is_empty() {
        return None;
    }
    data
}

#[cfg(test)]
mod ordering_tests {
    use super::*;

    #[test]
    fn x_collect_sorts_nested_wire_payload() {
        let target = AuthorizedPluginTarget::ManifestAction {
            package_id: "x".into(),
            action_name: "collect".into(),
            version: "0.1.0".into(),
            integrity_digest: "digest".into(),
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
        let result = XWorkflowCommand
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
            Some(
                &br#"{"context":{"a":2,"z":1},"options":{"a":{"a":3,"z":2},"z":1},"version":"1"}"#
                    [..]
            )
        );
    }
}
