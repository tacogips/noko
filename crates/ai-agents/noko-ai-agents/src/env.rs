use std::path::PathBuf;

use crate::core::{AgentError, EnvMap, Vendor};

pub const RESERVED_RUNTIME_ENV_VARS: [&str; 18] = [
    "NOKO_AGENT_BACKEND",
    "NOKO_WORKFLOW_ID",
    "NOKO_SESSION_ID",
    "NOKO_STEP_ID",
    "NOKO_NODE_ID",
    "NOKO_EXECUTION_INDEX",
    "RIELA_AGENT_BACKEND",
    "RIELA_WORKFLOW_ID",
    "RIELA_SESSION_ID",
    "RIELA_STEP_ID",
    "RIELA_NODE_ID",
    "RIELA_EXECUTION_INDEX",
    "VEMNA_AGENT_BACKEND",
    "VEMNA_WORKFLOW_ID",
    "VEMNA_SESSION_ID",
    "VEMNA_STEP_ID",
    "VEMNA_NODE_ID",
    "VEMNA_EXECUTION_INDEX",
];

pub fn is_reserved_runtime_env(name: &str) -> bool {
    RESERVED_RUNTIME_ENV_VARS.contains(&name)
}

pub fn resolve_with_legacy<'a>(
    env: &'a EnvMap,
    canonical: &str,
    legacy: &str,
) -> Result<Option<&'a str>, AgentError> {
    let current = env
        .get(canonical)
        .map(String::as_str)
        .filter(|v| !v.is_empty());
    let previous = env
        .get(legacy)
        .map(String::as_str)
        .filter(|v| !v.is_empty());
    match (current, previous) {
        (Some(a), Some(b)) if a != b => Err(AgentError::EnvConflict {
            canonical: canonical.to_owned(),
            legacy: legacy.to_owned(),
        }),
        _ => Ok(current.or(previous)),
    }
}

pub fn resolve_vendor_executable(
    vendor: Vendor,
    explicit: Option<&str>,
    env: &EnvMap,
) -> Result<String, AgentError> {
    if let Some(value) = explicit.filter(|value| !value.is_empty()) {
        return Ok(value.to_owned());
    }
    if vendor == Vendor::MuseAcp
        && let Some(value) = env
            .get("NOKO_MUSE_AGENT_EXECUTABLE")
            .filter(|value| !value.is_empty())
    {
        return Ok(value.clone());
    }
    let aliases = match vendor {
        Vendor::ClaudeCode => Some((
            "NOKO_CLAUDE_CODE_AGENT_EXECUTABLE",
            "RIELA_CLAUDE_CODE_AGENT_EXECUTABLE",
        )),
        Vendor::Codex => Some((
            "NOKO_CODEX_AGENT_EXECUTABLE",
            "RIELA_CODEX_AGENT_EXECUTABLE",
        )),
        Vendor::Antigravity => Some((
            "NOKO_ANTIGRAVITY_AGENT_EXECUTABLE",
            "RIELA_ANTIGRAVITY_AGENT_EXECUTABLE",
        )),
        Vendor::Cursor => Some((
            "NOKO_CURSOR_CLI_AGENT_EXECUTABLE",
            "RIELA_CURSOR_CLI_AGENT_EXECUTABLE",
        )),
        _ => None,
    };
    if let Some((canonical, legacy)) = aliases
        && let Some(value) = resolve_with_legacy(env, canonical, legacy)?
    {
        return Ok(value.to_owned());
    }
    vendor
        .default_executable()
        .map(str::to_owned)
        .ok_or_else(|| AgentError::InvalidParams("vendor has no executable".to_owned()))
}

pub fn resolve_pricing_cache_dirs(env: &EnvMap) -> Option<(PathBuf, PathBuf)> {
    let base = env
        .get("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| {
            env.get("HOME").filter(|home| !home.is_empty()).map(|home| {
                let home = PathBuf::from(home);
                if cfg!(target_os = "macos") {
                    home.join("Library/Caches")
                } else {
                    home.join(".cache")
                }
            })
        })?;
    Some((base.join("noko-ai-agents"), base.join("agent-gateway")))
}
