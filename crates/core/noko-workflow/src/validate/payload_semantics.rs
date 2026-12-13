//! Cross-field checks for supported payload declarations.
use super::{ValidationIssue, issue};
use crate::instance::Backend;
use crate::model::{AgentToolPolicy, BackendPolicy, ToolMode, ToolPreset};
use serde_json::{Map, Value};
/// Returns whether the execution backend can enforce the requested tool preset.
#[must_use]
pub fn supports_tool_preset(preset: &ToolPreset, backend: &Backend) -> bool {
    match backend {
        Backend::CodexAgent | Backend::ClaudeCodeAgent => true,
        Backend::OpenAi | Backend::Anthropic | Backend::Gemini => {
            *preset != ToolPreset::ShellReadonly
        }
        Backend::Cursor => *preset == ToolPreset::None,
        Backend::CursorCliAgent
        | Backend::KiroAcpAgent
        | Backend::OpenCodeAcpAgent
        | Backend::MuseAcpAgent => *preset == ToolPreset::ShellReadonly,
        Backend::PiRpcAgent | Backend::AntigravityAgent => false,
    }
}
pub(super) fn resolved_registry_payload(
    payload: Option<&Value>,
    default_backend: Option<&str>,
) -> bool {
    matches!(
        payload.and_then(|payload| crate::agent_node::payload_node_type(payload, default_backend)),
        Some("agent" | "command" | "container" | "sleep" | "user-action")
    )
}
pub(super) fn validate(fields: &Map<String, Value>, path: &str, issues: &mut Vec<ValidationIssue>) {
    if fields.contains_key("apiKeyEnvironment") && !fields.contains_key("baseURL") {
        issues.push(issue(
            &format!("{path}/apiKeyEnvironment"),
            "missingBaseUrl",
            "API key environment requires a base URL",
        ));
    }
    let Some(policy) = fields
        .get("agentToolPolicy")
        .and_then(|v| serde_json::from_value::<AgentToolPolicy>(v.clone()).ok())
    else {
        return;
    };
    let Some(preset) = &policy.preset else {
        return;
    };
    let invalid_mode = policy.mode == Some(ToolMode::BackendDefault);
    let backend = fields
        .get("executionBackend")
        .and_then(|v| serde_json::from_value::<Backend>(v.clone()).ok());
    let selection = fields
        .get("backendPolicy")
        .and_then(|v| serde_json::from_value::<BackendPolicy>(v.clone()).ok());
    let supported = if let Some(backend) = backend {
        supports_tool_preset(preset, &backend)
    } else if let Some(selection) = selection {
        !selection.allowed.is_empty()
            && selection
                .allowed
                .iter()
                .all(|backend| supports_tool_preset(preset, backend))
    } else {
        false
    };
    if invalid_mode || !supported {
        issues.push(issue(
            &format!("{path}/agentToolPolicy"),
            "invalidToolPolicy",
            "tool preset is incompatible with the selected backend or mode",
        ));
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn preset_must_have_compatible_backend() {
        for (preset, valid) in [
            ("shell-readonly", true),
            ("none", false),
            ("web-search", false),
        ] {
            let value =
                json!({"agentToolPolicy":{"preset":preset},"executionBackend":"muse-acp-agent"});
            let mut issues = Vec::new();
            validate(value.as_object().unwrap(), "/node", &mut issues);
            assert_eq!(issues.is_empty(), valid);
            if !valid {
                assert_eq!(issues[0].code, "invalidToolPolicy");
            }
        }
        for (value, valid) in [
            (
                json!({"agentToolPolicy":{"preset":"none"},"executionBackend":"codex-agent"}),
                true,
            ),
            (
                json!({"agentToolPolicy":{"preset":"web-search"},"executionBackend":"official/cursor-sdk"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"codex-agent"}),
                true,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"official/cursor-sdk"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"none","mode":"backend-default"},"executionBackend":"codex-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"cursor-cli-agent"}),
                true,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"kiro-acp-agent"}),
                true,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"opencode-acp-agent"}),
                true,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"pi-rpc-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"none"},"executionBackend":"cursor-cli-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"none"},"executionBackend":"antigravity-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"web-search"},"executionBackend":"antigravity-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"preset":"shell-readonly"},"executionBackend":"antigravity-agent"}),
                false,
            ),
            (
                json!({"agentToolPolicy":{"antigravityArguments":["--flag"]},"executionBackend":"antigravity-agent"}),
                true,
            ),
            (json!({"agentToolPolicy":{"preset":"none"}}), false),
            (json!({"apiKeyEnvironment":"TOKEN"}), false),
        ] {
            let mut issues = Vec::new();
            validate(value.as_object().unwrap(), "/node", &mut issues);
            assert_eq!(issues.is_empty(), valid);
        }
    }
}
