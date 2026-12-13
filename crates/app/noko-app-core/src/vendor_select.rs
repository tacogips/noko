//! Select a vendor from explicit configuration, executables, or credentials.
use std::{collections::BTreeMap, path::PathBuf};
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SelectedVendor {
    Codex,
    Claude,
    CursorAcp,
    KiroAcp,
    OpenCodeAcp,
    MuseAcp,
    PiRpc,
}
fn named(name: &str) -> Option<SelectedVendor> {
    match name {
        "kiro" | "kiro-cli" | "kiro-acp" => Some(SelectedVendor::KiroAcp),
        "opencode" | "opencode-acp" => Some(SelectedVendor::OpenCodeAcp),
        "muse" | "muse-acp" => Some(SelectedVendor::MuseAcp),
        "pi" | "pi-rpc" => Some(SelectedVendor::PiRpc),
        "codex" => Some(SelectedVendor::Codex),
        "claude" => Some(SelectedVendor::Claude),
        "cursor" | "cursor-agent" | "cursor-acp" => Some(SelectedVendor::CursorAcp),
        _ => None,
    }
}
pub fn auto_select(
    path_dirs: &[PathBuf],
    env: &BTreeMap<String, String>,
    explicit: Option<&str>,
) -> Option<SelectedVendor> {
    if let Some(value) = explicit {
        return named(value);
    }
    for executable in [
        "codex",
        "claude",
        "cursor-agent",
        "kiro-cli",
        "opencode",
        "pi",
        "muse",
    ] {
        if path_dirs
            .iter()
            .any(|dir| is_executable(&dir.join(executable)))
        {
            return named(executable);
        }
    }
    for (key, vendor) in [
        ("OPENAI_API_KEY", "codex"),
        ("ANTHROPIC_API_KEY", "claude"),
        ("CLAUDE_API_KEY", "claude"),
        ("CURSOR_API_KEY", "cursor-acp"),
    ] {
        if env.get(key).is_some_and(|value| !value.is_empty()) {
            return named(vendor);
        }
    }
    None
}
fn is_executable(path: &std::path::Path) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.is_file() && metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        metadata.is_file()
    }
}
