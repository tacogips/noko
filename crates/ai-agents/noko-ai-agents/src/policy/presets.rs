use crate::core::{ToolPolicyPreset, Vendor};
pub const CODEX_DISABLED_FEATURES: [&str; 18] = [
    "apps",
    "auth_elicitation",
    "browser_annotation_api",
    "browser_use",
    "browser_use_external",
    "browser_use_full_cdp_access",
    "computer_use",
    "goals",
    "image_generation",
    "in_app_browser",
    "memories",
    "plugin_sharing",
    "plugins",
    "remote_plugin",
    "shell_tool",
    "unified_exec",
    "unified_exec_tty",
    "view_image",
];
pub fn supports_preset(vendor: Vendor, preset: ToolPolicyPreset) -> bool {
    use noko_workflow::{instance::Backend, model::ToolPreset};
    let backend = match vendor {
        Vendor::ClaudeCode => Backend::ClaudeCodeAgent,
        Vendor::Codex => Backend::CodexAgent,
        Vendor::Cursor | Vendor::CursorAcp => Backend::CursorCliAgent,
        Vendor::KiroAcp => Backend::KiroAcpAgent,
        Vendor::OpenCodeAcp => Backend::OpenCodeAcpAgent,
        Vendor::MuseAcp => Backend::MuseAcpAgent,
        Vendor::PiRpc => Backend::PiRpcAgent,
        Vendor::CursorApi => Backend::Cursor,
        Vendor::OpenAi => Backend::OpenAi,
        Vendor::Anthropic => Backend::Anthropic,
        Vendor::Gemini => Backend::Gemini,
        Vendor::Antigravity => Backend::AntigravityAgent,
        Vendor::OpenRouter => return false,
    };
    let preset = match preset {
        ToolPolicyPreset::NoTools => ToolPreset::None,
        ToolPolicyPreset::WebSearch => ToolPreset::WebSearch,
        ToolPolicyPreset::ShellReadonly => ToolPreset::ShellReadonly,
    };
    noko_workflow::validate::supports_tool_preset(&preset, &backend)
}
pub fn codex_preset_arguments(
    preset: ToolPolicyPreset,
    session_reuse: bool,
    keep_client_mcp: bool,
) -> Vec<String> {
    let search = if preset == ToolPolicyPreset::WebSearch {
        "live"
    } else {
        "disabled"
    };
    let mut result: Vec<String> = [
        "--ignore-user-config",
        "--ignore-rules",
        "--strict-config",
        "-c",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    result.push(format!("web_search=\"{search}\""));
    result.extend(
        [
            "-c",
            "tools.experimental_request_user_input.enabled=false",
            "-c",
            "tools.update_plan.enabled=false",
        ]
        .into_iter()
        .map(str::to_owned),
    );
    if !(preset == ToolPolicyPreset::NoTools && keep_client_mcp) {
        result.extend(["-c".into(), "mcp_servers={}".into()]);
    }
    result.push("--skip-git-repo-check".into());
    if !session_reuse {
        result.push("--ephemeral".into());
    }
    for feature in CODEX_DISABLED_FEATURES {
        if preset == ToolPolicyPreset::ShellReadonly
            && matches!(feature, "shell_tool" | "unified_exec")
        {
            continue;
        }
        result.extend(["--disable".into(), feature.into()]);
    }
    result
}
pub fn claude_preset_arguments(preset: ToolPolicyPreset, keep_client_mcp: bool) -> Vec<String> {
    let mut result = vec![
        "--tools".into(),
        match preset {
            ToolPolicyPreset::NoTools => "",
            ToolPolicyPreset::WebSearch => "WebSearch",
            ToolPolicyPreset::ShellReadonly => "Bash",
        }
        .into(),
    ];
    if preset == ToolPolicyPreset::WebSearch {
        result.extend(["--allowedTools".into(), "WebSearch".into()]);
    }
    if preset == ToolPolicyPreset::ShellReadonly {
        result.extend(["--allowedTools".into(), "Bash".into()]);
    }
    result.push("--strict-mcp-config".into());
    if !(preset == ToolPolicyPreset::NoTools && keep_client_mcp) {
        result.extend(["--mcp-config".into(), "{\"mcpServers\":{}}".into()]);
    }
    result.extend([
        "--disable-slash-commands".into(),
        "--setting-sources".into(),
        "".into(),
    ]);
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_readonly_enables_only_shell_on_supported_cli_vendors() {
        let preset = ToolPolicyPreset::ShellReadonly;
        assert!(supports_preset(Vendor::Codex, preset));
        assert!(supports_preset(Vendor::ClaudeCode, preset));
        assert!(!supports_preset(Vendor::OpenAi, preset));
        assert!(!supports_preset(Vendor::CursorApi, preset));
        let codex = codex_preset_arguments(preset, false, false);
        assert!(codex.contains(&"web_search=\"disabled\"".to_owned()));
        assert!(!codex.windows(2).any(|w| w == ["--disable", "shell_tool"]));
        assert!(!codex.windows(2).any(|w| w == ["--disable", "unified_exec"]));
        let claude = claude_preset_arguments(preset, false);
        assert!(claude.windows(2).any(|w| w == ["--tools", "Bash"]));
        assert!(claude.windows(2).any(|w| w == ["--allowedTools", "Bash"]));
    }

    #[test]
    fn antigravity_supports_no_preset() {
        for preset in [
            ToolPolicyPreset::NoTools,
            ToolPolicyPreset::WebSearch,
            ToolPolicyPreset::ShellReadonly,
        ] {
            assert!(!supports_preset(Vendor::Antigravity, preset));
        }
    }
}
