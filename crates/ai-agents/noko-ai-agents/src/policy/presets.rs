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
    match vendor {
        Vendor::ClaudeCode
        | Vendor::Codex
        | Vendor::OpenAi
        | Vendor::Anthropic
        | Vendor::Gemini => true,
        Vendor::CursorApi => preset == ToolPolicyPreset::NoTools,
        _ => false,
    }
}
pub fn codex_preset_arguments(
    preset: ToolPolicyPreset,
    session_reuse: bool,
    keep_client_mcp: bool,
) -> Vec<String> {
    let search = if preset == ToolPolicyPreset::NoTools {
        "disabled"
    } else {
        "live"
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
        result.extend(["--disable".into(), feature.into()]);
    }
    result
}
pub fn claude_preset_arguments(preset: ToolPolicyPreset, keep_client_mcp: bool) -> Vec<String> {
    let mut result = vec![
        "--tools".into(),
        if preset == ToolPolicyPreset::NoTools {
            ""
        } else {
            "WebSearch"
        }
        .into(),
    ];
    if preset == ToolPolicyPreset::WebSearch {
        result.extend(["--allowedTools".into(), "WebSearch".into()]);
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
