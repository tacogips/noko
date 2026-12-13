//! Validated Muse ACP startup options.
use crate::core::AgentError;

pub const DEFAULT_MODEL_PLACEHOLDER: &str = "muse";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelSelection {
    AgentDefault,
    Concrete(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MuseLaunchPlan {
    pub argv: Vec<String>,
    pub resolved_model: ModelSelection,
    pub no_session_log: bool,
}

fn invalid(message: &str) -> AgentError {
    AgentError::InvalidParams(message.into())
}

fn validate_model(model: &str) -> Result<ModelSelection, AgentError> {
    if model.is_empty()
        || model.trim() != model
        || model.len() > 256
        || model.starts_with('-')
        || model.bytes().any(|c| c.is_ascii_control())
    {
        return Err(invalid("invalid Muse ACP model"));
    }
    if model == DEFAULT_MODEL_PLACEHOLDER {
        Ok(ModelSelection::AgentDefault)
    } else {
        Ok(ModelSelection::Concrete(model.into()))
    }
}

pub fn resolve_startup_model(
    config_model: Option<&str>,
    arg_model: Option<&str>,
    allowed_model: Option<&str>,
) -> Result<ModelSelection, AgentError> {
    let config = config_model.map(validate_model).transpose()?;
    let arg = arg_model.map(validate_model).transpose()?;
    if config.is_some() && arg.is_some() && config != arg {
        return Err(invalid("conflicting Muse ACP model options"));
    }
    let selected = config.or(arg).unwrap_or(ModelSelection::AgentDefault);
    if let (ModelSelection::Concrete(model), Some(allowed)) = (&selected, allowed_model)
        && model != allowed
    {
        return Err(invalid("Muse ACP model is not granted"));
    }
    Ok(selected)
}

pub fn build_launch_plan(
    arguments: &[String],
    config_provider: Option<&str>,
    config_model: Option<&str>,
    allowed_model: Option<&str>,
    vendor_session_id: Option<&str>,
    session_reuse: bool,
) -> Result<MuseLaunchPlan, AgentError> {
    let mut provider = config_provider;
    let mut model = None;
    let mut no_session_log = false;
    let mut args = arguments.iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--provider" if provider.is_none() => {
                provider = Some(
                    args.next()
                        .ok_or_else(|| invalid("missing Muse ACP provider"))?
                        .as_str(),
                )
            }
            "--model" if model.is_none() => {
                model = Some(
                    args.next()
                        .ok_or_else(|| invalid("missing Muse ACP model"))?
                        .as_str(),
                )
            }
            "--no-session-log" if !no_session_log => no_session_log = true,
            _ => return Err(invalid("unsupported Muse ACP argument")),
        }
    }
    if provider.is_some_and(|p| !matches!(p, "echo" | "meta" | "local")) {
        return Err(invalid("invalid Muse ACP provider"));
    }
    if no_session_log && (vendor_session_id.is_some() || session_reuse) {
        return Err(invalid("Muse ACP session log required for resume"));
    }
    let resolved_model = resolve_startup_model(config_model, model, allowed_model)?;
    let mut argv = vec!["acp".into()];
    if let Some(provider) = provider {
        argv.extend(["--provider".into(), provider.into()]);
    }
    if let ModelSelection::Concrete(model) = &resolved_model {
        argv.extend(["--model".into(), model.clone()]);
    }
    if no_session_log {
        argv.push("--no-session-log".into());
    }
    Ok(MuseLaunchPlan {
        argv,
        resolved_model,
        no_session_log,
    })
}
