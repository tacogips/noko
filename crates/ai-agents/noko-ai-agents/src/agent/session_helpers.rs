use super::session::internal;
use crate::core::{
    AgentError, ChildEnvironment, CodexError, Effort, ImageInput, McpServer, SessionConfig,
    TurnInput,
};
use noko_acp::wire::{AcpError, ErrorCode};
use serde_json::{Value, json};
use std::path::PathBuf;

pub(super) fn invalid(message: &str) -> AcpError {
    AcpError::new(ErrorCode::InvalidParams, message)
}
pub(super) fn normalized_path(path: &std::path::Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                result.pop();
            }
            other => result.push(other.as_os_str()),
        }
    }
    result
}
pub(super) fn map_error(error: AgentError) -> AcpError {
    map_error_ref(&error)
}
pub(super) fn map_error_ref(error: &AgentError) -> AcpError {
    match error {
        AgentError::Cancelled => AcpError::new(ErrorCode::RequestCancelled, "cancelled"),
        AgentError::InvalidParams(message)
        | AgentError::UnsupportedProtocolVersion(message)
        | AgentError::Codex(CodexError::InvalidParams(message)) => invalid(message),
        AgentError::Codex(CodexError::AuthFileNotFound(path)) => {
            invalid(&format!("authentication file not found: {path:?}"))
        }
        AgentError::UnsupportedCapability { code, message }
        | AgentError::Protocol { code, message }
        | AgentError::Transport { code, message, .. }
        | AgentError::Codex(CodexError::Protocol { code, message }) => AcpError {
            code: *code,
            message: message.clone(),
            data: None,
        },
        AgentError::Codex(CodexError::Transport(message)) => AcpError {
            code: -32012,
            message: message.clone(),
            data: None,
        },
        AgentError::Codex(CodexError::EphemeralDead) => AcpError {
            code: -32012,
            message: "session process exited".into(),
            data: None,
        },
        other => internal(&other.to_string()),
    }
}
pub(super) fn session_id(params: &Value) -> Result<&str, AcpError> {
    params
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("sessionId required"))
}
pub(super) fn input(params: &Value) -> TurnInput {
    let prompt = params
        .get("prompt")
        .and_then(Value::as_array)
        .map(|blocks| {
            blocks
                .iter()
                .filter_map(|b| b.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .or_else(|| {
            params
                .get("prompt")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_default();
    TurnInput {
        prompt,
        images: params
            .get("prompt")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter(|item| item.get("type").and_then(Value::as_str) == Some("image"))
                    .map(|item| ImageInput {
                        mime_type: item
                            .get("mimeType")
                            .and_then(Value::as_str)
                            .unwrap_or("application/octet-stream")
                            .into(),
                        data_base64: item.get("data").and_then(Value::as_str).map(str::to_owned),
                        local_path: item.get("path").and_then(Value::as_str).map(PathBuf::from),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        output_schema: params.get("outputSchema").cloned(),
        model_override: None,
        effort_override: None,
    }
}
pub(super) fn mcp(params: &Value) -> Result<Vec<McpServer>, AcpError> {
    let Some(raw) = params.get("mcpServers") else {
        return Ok(Vec::new());
    };
    let array = raw
        .as_array()
        .ok_or_else(|| invalid("mcpServers must be an array"))?;
    array
        .iter()
        .map(|item| {
            let mut env = ChildEnvironment::new();
            if let Some(entries) = item.get("env") {
                for entry in entries
                    .as_array()
                    .ok_or_else(|| invalid("invalid MCP environment"))?
                {
                    let name = entry
                        .get("name")
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("invalid MCP environment name"))?;
                    let value = entry
                        .get("value")
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("invalid MCP environment value"))?;
                    env.insert(name, value);
                }
            }
            let args = match item.get("args") {
                None => Vec::new(),
                Some(args) => args
                    .as_array()
                    .ok_or_else(|| invalid("invalid MCP arguments"))?
                    .iter()
                    .map(|arg| {
                        arg.as_str()
                            .map(str::to_owned)
                            .ok_or_else(|| invalid("invalid MCP argument"))
                    })
                    .collect::<Result<Vec<_>, _>>()?,
            };
            Ok(McpServer {
                name: item
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or_else(|| invalid("MCP name required"))?
                    .into(),
                server_type: item.get("type").and_then(Value::as_str).map(str::to_owned),
                command: item
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .into(),
                args,
                env,
            })
        })
        .collect()
}

pub(super) fn config_options(config: &SessionConfig, v2: bool) -> Vec<Value> {
    let Some(effort) = config.effort else {
        return Vec::new();
    };
    let options: Vec<_> = [
        Effort::None,
        Effort::Low,
        Effort::Medium,
        Effort::High,
        Effort::XHigh,
        Effort::Max,
    ]
    .into_iter()
    .map(|value| json!({"value":value.as_str(),"name":value.as_str()}))
    .collect();
    if v2 {
        vec![
            json!({"configId":"effort","name":"Effort","type":"select","currentValue":{"type":"select","value":effort.as_str()},"options":options}),
        ]
    } else {
        vec![
            json!({"id":"effort","name":"Effort","type":"select","currentValue":effort.as_str(),"options":options}),
        ]
    }
}
