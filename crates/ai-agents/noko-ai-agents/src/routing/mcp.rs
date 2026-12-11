use crate::core::{AgentError, McpServer, Vendor};
use serde_json::json;
use std::{
    collections::{BTreeMap, HashSet},
    path::Path,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AcpMcpMode {
    V1,
    V2,
}
pub fn validate_mcp_servers(
    mode: AcpMcpMode,
    vendor: Vendor,
    servers: &[McpServer],
) -> Result<Vec<McpServer>, AgentError> {
    if !vendor.supports_mcp() {
        return if mode == AcpMcpMode::V1 || servers.is_empty() {
            Ok(Vec::new())
        } else {
            Err(AgentError::InvalidParams(
                "MCP unsupported by vendor".into(),
            ))
        };
    }
    let mut names = HashSet::new();
    for server in servers {
        let stdio = matches!(
            (mode, server.server_type.as_deref()),
            (_, Some("stdio")) | (AcpMcpMode::V1, None)
        );
        if !stdio
            || server.command.is_empty()
            || (mode == AcpMcpMode::V2
                && (!Path::new(&server.command).is_absolute() || !names.insert(&server.name)))
        {
            return Err(AgentError::InvalidParams(
                "invalid MCP server configuration".into(),
            ));
        }
    }
    Ok(servers.to_vec())
}
pub fn claude_mcp_config_args(servers: &[McpServer]) -> Result<Vec<String>, AgentError> {
    let mut entries = serde_json::Map::new();
    for server in servers {
        let env: BTreeMap<&str, &str> = server.env.iter_exposed().collect();
        entries.insert(
            server.name.clone(),
            json!({"command": server.command, "args": server.args, "env": env}),
        );
    }
    let mut config = json!({"mcpServers": entries});
    config.sort_all_objects();
    let text = serde_json::to_string(&config).map_err(|e| AgentError::Internal(e.to_string()))?;
    Ok(vec!["--mcp-config".into(), text])
}
fn key(name: &str) -> String {
    let mut result = String::new();
    for byte in name.bytes() {
        if byte.is_ascii_alphanumeric() || byte == b'-' {
            result.push(char::from(byte));
        } else {
            result.push_str(&format!("_{byte:02x}"));
        }
    }
    if result.is_empty() {
        result.push('_');
    }
    result
}
fn quoted(value: &str) -> String {
    serde_json::to_string(value).unwrap_or_default()
}
pub fn codex_mcp_override_args(servers: &[McpServer]) -> Vec<String> {
    let mut out = Vec::new();
    for server in servers {
        let prefix = format!("mcp_servers.{}", key(&server.name));
        let args = format!(
            "[{}]",
            server
                .args
                .iter()
                .map(|x| quoted(x))
                .collect::<Vec<_>>()
                .join(",")
        );
        let env = server
            .env
            .iter_exposed()
            .map(|(k, v)| format!("{}={}", quoted(k), quoted(v)))
            .collect::<Vec<_>>()
            .join(",");
        for (field, value) in [
            ("command", quoted(&server.command)),
            ("args", args),
            ("env", format!("{{{env}}}")),
        ] {
            out.extend(["-c".into(), format!("{prefix}.{field}={value}")]);
        }
    }
    out
}
