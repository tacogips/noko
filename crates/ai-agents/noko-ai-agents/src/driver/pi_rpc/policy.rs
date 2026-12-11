//! Pure admission boundary for a host-confined pi process.
use crate::core::ChildEnvironment;
use std::{collections::BTreeSet, path::PathBuf};

/// Host-provided grants for a pi invocation.
#[derive(Debug, Clone, Default)]
pub struct PiGrant {
    pub allowed_models: BTreeSet<String>,
    pub allowed_tools: BTreeSet<String>,
    pub live_credential: bool,
}
/// Requested launch parameters.
#[derive(Debug, Clone)]
pub struct PiLaunchRequest {
    pub launcher: PathBuf,
    pub working_dir: PathBuf,
    pub model: String,
    pub tools: BTreeSet<String>,
    pub credential: ChildEnvironment,
}
/// Admitted launch arguments and explicitly allowed environment.
#[derive(Debug, Clone)]
pub struct PiLaunchPlan {
    pub launcher: PathBuf,
    pub working_dir: PathBuf,
    pub argv: Vec<String>,
    pub env: ChildEnvironment,
    pub model: Option<String>,
}
/// A request exceeded its host grant or failed validation.
#[derive(Debug, thiserror::Error)]
#[error("pi launch request is not admitted: {0}")]
pub struct PiAdmissionError(pub &'static str);

/// Validate paths, model, tool and credential grants before spawning pi.
pub fn admit(grant: &PiGrant, request: &PiLaunchRequest) -> Result<PiLaunchPlan, PiAdmissionError> {
    if !request.launcher.is_absolute()
        || !request.launcher.is_file()
        || !request.working_dir.is_absolute()
        || !request.working_dir.is_dir()
    {
        return Err(PiAdmissionError("invalid launcher or working directory"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if request
            .launcher
            .metadata()
            .map_err(|_| PiAdmissionError("invalid launcher"))?
            .permissions()
            .mode()
            & 0o111
            == 0
        {
            return Err(PiAdmissionError("launcher is not executable"));
        }
    }
    let model = if request.model == "pi" {
        None
    } else {
        if !grant.allowed_models.contains(&request.model)
            || !request
                .model
                .split_once('/')
                .is_some_and(|(vendor, model)| {
                    !vendor.is_empty()
                        && !model.is_empty()
                        && !model.contains('/')
                        && vendor.bytes().chain(model.bytes()).all(|b| {
                            b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':')
                        })
                })
            || request.model.starts_with('-')
            || request.model.chars().any(char::is_control)
        {
            return Err(PiAdmissionError("model is not granted"));
        }
        Some(request.model.clone())
    };
    if !request.tools.is_subset(&grant.allowed_tools)
        || request.tools.iter().any(|tool| {
            tool.is_empty()
                || !tool
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
    {
        return Err(PiAdmissionError("tools are not granted"));
    }
    let mut argv = [
        "--mode",
        "rpc",
        "--no-session",
        "--no-extensions",
        "--no-skills",
        "--no-prompt-templates",
        "--no-themes",
        "--no-context-files",
        "--no-mcp",
        "--no-approve",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect::<Vec<_>>();
    if request.tools.is_empty() {
        argv.push("--no-tools".into());
    } else {
        argv.extend([
            "--tools".into(),
            request.tools.iter().cloned().collect::<Vec<_>>().join(","),
        ]);
    }
    if let Some(model) = &model {
        argv.extend([
            "--provider".into(),
            "openrouter".into(),
            "--model".into(),
            model.clone(),
        ]);
    }
    let mut env = ChildEnvironment::new();
    for (key, value) in request.credential.iter_exposed() {
        if key != "OPENROUTER_API_KEY" || !grant.live_credential || value.is_empty() {
            return Err(PiAdmissionError("credential is not granted"));
        }
        env.insert(key, value);
    }
    Ok(PiLaunchPlan {
        launcher: request.launcher.clone(),
        working_dir: request.working_dir.clone(),
        argv,
        env,
        model,
    })
}
