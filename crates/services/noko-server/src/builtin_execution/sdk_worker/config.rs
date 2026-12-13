//! Strict authored configuration and bounded rendering.
use super::{AuthorizedGrant, SdkWorkerKind};
use noko_adapter::workflow_plugin::data::render_config;
use noko_session::AdapterError;
use serde_json::{Map, Value};

/// The only authored values admitted to a text-only worker.
#[derive(Debug, PartialEq, Eq)]
pub struct WorkerConfig {
    pub model: String,
    pub prompt: String,
    pub system_prompt: Option<String>,
    pub max_tokens: Option<u32>,
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized SDK worker request".into())
}

/// Validate author-controlled keys before rendering, then enforce host limits.
pub fn parse(
    version: Option<&str>,
    config: &Map<String, Value>,
    input: &Value,
    authorized: &AuthorizedGrant<'_>,
) -> Result<WorkerConfig, AdapterError> {
    let grant = authorized.0;
    if version.is_some_and(|v| v != "1")
        || config.keys().any(|key| {
            ![
                "model",
                "promptTemplate",
                "systemPromptTemplate",
                "variables",
                "maxTokens",
            ]
            .contains(&key.as_str())
        })
    {
        return Err(invalid());
    }
    if matches!(
        grant.kind,
        SdkWorkerKind::Cursor
            | SdkWorkerKind::Kiro
            | SdkWorkerKind::Muse
            | SdkWorkerKind::OpenCode
            | SdkWorkerKind::Pi
    ) && (config.contains_key("maxTokens") || config.contains_key("systemPromptTemplate"))
    {
        return Err(invalid());
    }
    let model = match config.get("model") {
        None if matches!(
            grant.kind,
            SdkWorkerKind::Cursor
                | SdkWorkerKind::Kiro
                | SdkWorkerKind::Muse
                | SdkWorkerKind::OpenCode
                | SdkWorkerKind::Pi
        ) =>
        {
            grant.default_model.clone()
        }
        Some(Value::String(model)) if grant.models.contains(model) => model.clone(),
        _ => return Err(invalid()),
    };
    let max_tokens = match config.get("maxTokens") {
        None => None,
        Some(value) => Some(
            value
                .as_u64()
                .and_then(|v| u32::try_from(v).ok())
                .filter(|v| *v > 0 && *v <= grant.max_tokens_ceiling)
                .ok_or_else(invalid)?,
        ),
    };
    let variables = match config.get("variables") {
        None => Map::new(),
        Some(Value::Object(map)) => map.clone(),
        _ => return Err(invalid()),
    };
    let variables = render_config("noko/sdk-worker", &variables, input).map_err(|_| invalid())?;
    let mut templates = Map::new();
    for key in ["promptTemplate", "systemPromptTemplate"] {
        if let Some(value) = config.get(key) {
            if !value.is_string() {
                return Err(invalid());
            }
            templates.insert(key.into(), value.clone());
        }
    }
    let rendered = render_config("noko/sdk-worker", &templates, &Value::Object(variables))
        .map_err(|_| invalid())?;
    let prompt = rendered
        .get("promptTemplate")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(invalid)?
        .to_owned();
    let system_prompt = rendered
        .get("systemPromptTemplate")
        .map(|v| v.as_str().map(str::to_owned).ok_or_else(invalid))
        .transpose()?;
    if prompt
        .len()
        .checked_add(system_prompt.as_ref().map_or(0, String::len))
        .is_none_or(|size| size > grant.max_prompt_bytes)
    {
        return Err(invalid());
    }
    Ok(WorkerConfig {
        model,
        prompt,
        system_prompt,
        max_tokens,
    })
}
