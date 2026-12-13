//! Riela's per-vendor forms of the authored `effort` and `agentSandbox`.

use noko_ai_agents::core::Effort;
use noko_session::AdapterError;
use noko_workflow::instance::AgentSandbox;
use serde_json::Value;

use crate::AgentBackend;

/// Cursor takes reasoning effort as part of the model name.
pub(super) fn cursor_model(model: &str, effort: Effort) -> String {
    if model.starts_with("composer-") || !model.contains('-') {
        return model.to_owned();
    }
    let (base, fast) = match model.strip_suffix("-fast") {
        Some(base) => (base, "-fast"),
        None => (model, ""),
    };
    let extra_high = base == "gpt-5.5" || base.starts_with("gpt-5.5-");
    let requested = if effort == Effort::XHigh && extra_high {
        "extra-high"
    } else {
        effort.as_str()
    };
    if let Some(stem) = base.strip_suffix("-extra-high") {
        return format!("{stem}-{requested}{fast}");
    }
    if let Some((stem, last)) = base.rsplit_once('-')
        && matches!(last, "none" | "low" | "medium" | "high" | "xhigh" | "max")
    {
        return format!("{stem}-{requested}{fast}");
    }
    if effort == Effort::Medium && !extra_high {
        return model.to_owned();
    }
    format!("{base}-{requested}{fast}")
}

/// Vendor arguments for an authored sandbox mode, or a fail-closed rejection.
pub(super) fn sandbox_arguments(
    backend: AgentBackend,
    value: Option<&Value>,
) -> Result<Vec<String>, AdapterError> {
    let sandbox: Option<AgentSandbox> = value
        .map(|value| serde_json::from_value(value.clone()))
        .transpose()
        .map_err(|_| AdapterError("invalid agent agentSandbox".into()))?;
    if backend == AgentBackend::Antigravity {
        return Ok(antigravity_sandbox_arguments(sandbox.as_ref()));
    }
    let Some(sandbox) = sandbox else {
        return Ok(Vec::new());
    };
    let unsupported = || AdapterError("unsupported agent agentSandbox for backend".into());
    let name = match sandbox {
        AgentSandbox::ReadOnly => "read-only",
        AgentSandbox::WorkspaceWrite => "workspace-write",
        AgentSandbox::DangerFullAccess => "danger-full-access",
    };
    match backend {
        AgentBackend::Codex => Ok(vec!["--sandbox".into(), name.into()]),
        // Unrestricted access is granted only to Codex.
        _ if matches!(sandbox, AgentSandbox::DangerFullAccess) => Err(unsupported()),
        AgentBackend::CursorAcp
        | AgentBackend::KiroAcp
        | AgentBackend::MuseAcp
        | AgentBackend::OpenCodeAcp => Ok(vec!["--sandbox".into(), name.into()]),
        AgentBackend::ClaudeCode => {
            let mode = if matches!(sandbox, AgentSandbox::ReadOnly) {
                "plan"
            } else {
                "acceptEdits"
            };
            Ok(vec!["--permission-mode".into(), mode.into()])
        }
        _ => Err(unsupported()),
    }
}

/// Antigravity runs headless, so every mode skips its permission prompts; an
/// unset mode is unrestricted, as in Riela.
fn antigravity_sandbox_arguments(sandbox: Option<&AgentSandbox>) -> Vec<String> {
    let mode: &[&str] = match sandbox {
        Some(AgentSandbox::ReadOnly) => &["--sandbox"],
        Some(AgentSandbox::WorkspaceWrite) => &["--mode", "accept-edits"],
        Some(AgentSandbox::DangerFullAccess) | None => &[],
    };
    mode.iter()
        .chain(&["--dangerously-skip-permissions"])
        .map(|argument| (*argument).to_owned())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn muse_sandbox_is_bounded() {
        for mode in ["read-only", "workspace-write"] {
            assert_eq!(
                sandbox_arguments(AgentBackend::MuseAcp, Some(&json!(mode))).unwrap(),
                ["--sandbox", mode]
            );
        }
        assert!(
            sandbox_arguments(AgentBackend::MuseAcp, Some(&json!("danger-full-access"))).is_err()
        );
    }

    #[test]
    fn cursor_effort_follows_riela_model_names() {
        for (model, effort, expected) in [
            ("auto", Effort::High, "auto"),
            ("composer-2-fast", Effort::High, "composer-2-fast"),
            ("opus-5", Effort::High, "opus-5-high"),
            ("opus-5-low-fast", Effort::High, "opus-5-high-fast"),
            ("opus-5", Effort::Medium, "opus-5"),
            ("gpt-5.5", Effort::XHigh, "gpt-5.5-extra-high"),
            ("gpt-5.5-extra-high", Effort::Low, "gpt-5.5-low"),
        ] {
            assert_eq!(cursor_model(model, effort), expected, "{model}");
        }
    }

    #[test]
    fn antigravity_sandbox_follows_the_adapter_contract() {
        let arguments =
            |value: Option<Value>| sandbox_arguments(AgentBackend::Antigravity, value.as_ref());
        let skip = "--dangerously-skip-permissions";
        assert_eq!(
            arguments(Some(json!("read-only"))).unwrap(),
            ["--sandbox", skip]
        );
        assert_eq!(
            arguments(Some(json!("workspace-write"))).unwrap(),
            ["--mode", "accept-edits", skip]
        );
        assert_eq!(
            arguments(Some(json!("danger-full-access"))).unwrap(),
            [skip]
        );
        assert_eq!(arguments(None).unwrap(), [skip]);
        assert!(arguments(Some(json!("bogus"))).is_err());
        assert!(arguments(Some(Value::Null)).is_err());
    }

    #[test]
    fn claude_sandbox_maps_to_permission_modes_without_full_access() {
        let claude = |mode: &str| sandbox_arguments(AgentBackend::ClaudeCode, Some(&json!(mode)));
        assert_eq!(claude("read-only").unwrap(), ["--permission-mode", "plan"]);
        assert_eq!(
            claude("workspace-write").unwrap(),
            ["--permission-mode", "acceptEdits"]
        );
        assert!(claude("danger-full-access").is_err());
        assert!(sandbox_arguments(AgentBackend::OpenAi, Some(&json!("read-only"))).is_err());
    }
}
