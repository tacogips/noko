use crate::core::{ChildEnvironment, EnvMap, Vendor};
use crate::env::is_reserved_runtime_env;
use thiserror::Error;
use url::{Host, Url};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnvVarName(String);
impl EnvVarName {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderConfiguration {
    pub name: String,
    pub base_url: Url,
    pub api_key_env: Option<EnvVarName>,
}
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum ProviderError {
    #[error("invalid provider name: {0}")]
    InvalidName(String),
    #[error("invalid provider base URL")]
    InvalidBaseUrl(String),
    #[error("invalid API key environment name: {0}")]
    InvalidApiKeyEnv(String),
    #[error("reserved API key environment name: {0}")]
    ReservedApiKeyEnv(String),
    #[error("missing API key in environment variable {env_var}")]
    MissingApiKey { env_var: String },
}
pub fn validate_provider(
    name: &str,
    base_url: &str,
    api_key_env: Option<&str>,
) -> Result<ProviderConfiguration, ProviderError> {
    let mut chars = name.bytes();
    if name.len() > 64
        || !chars
            .next()
            .is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        || !chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_' || c == b'-')
    {
        return Err(ProviderError::InvalidName(name.to_owned()));
    }
    let url =
        Url::parse(base_url).map_err(|_| ProviderError::InvalidBaseUrl(base_url.to_owned()))?;
    let loopback = matches!(url.host(), Some(Host::Domain("localhost")))
        || matches!(url.host(), Some(Host::Ipv4(ip)) if ip.octets() == [127,0,0,1])
        || matches!(url.host(), Some(Host::Ipv6(ip)) if ip.is_loopback());
    let authority = base_url
        .split_once("://")
        .map(|(_, tail)| tail.split(['/', '?', '#']).next().unwrap_or(""));
    if authority.is_none_or(|part| part.contains('@'))
        || url.host().is_none()
        || !(url.scheme() == "https" || (url.scheme() == "http" && loopback))
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(ProviderError::InvalidBaseUrl(base_url.to_owned()));
    }
    let api_key_env = api_key_env
        .map(|name| {
            let mut chars = name.bytes();
            if !chars
                .next()
                .is_some_and(|c| c.is_ascii_alphabetic() || c == b'_')
                || !chars.all(|c| c.is_ascii_alphanumeric() || c == b'_')
            {
                return Err(ProviderError::InvalidApiKeyEnv(name.to_owned()));
            }
            if is_reserved_runtime_env(name) {
                return Err(ProviderError::ReservedApiKeyEnv(name.to_owned()));
            }
            Ok(EnvVarName(name.to_owned()))
        })
        .transpose()?;
    Ok(ProviderConfiguration {
        name: name.to_owned(),
        base_url: url,
        api_key_env,
    })
}
pub fn resolve_implicit_provider(
    vendor: Vendor,
    provider_name: Option<&str>,
    base_url: Option<&str>,
    model: Option<&str>,
    api_key_env: Option<&str>,
) -> Result<Option<(ProviderConfiguration, Option<String>)>, ProviderError> {
    if !matches!(vendor, Vendor::Codex | Vendor::ClaudeCode) {
        return Ok(None);
    }
    let name = match (provider_name, base_url) {
        (Some(name), _) => name,
        (None, Some(_)) => "custom",
        (None, None) => return Ok(None),
    };
    let preset = name == "openrouter";
    let default_url = if vendor == Vendor::Codex {
        "https://openrouter.ai/api/v1"
    } else {
        "https://openrouter.ai/api"
    };
    let url = base_url
        .or(if preset { Some(default_url) } else { None })
        .ok_or_else(|| ProviderError::InvalidBaseUrl(String::new()))?;
    let key = api_key_env.or(if preset {
        Some("OPENROUTER_API_KEY")
    } else {
        None
    });
    let chosen_model = model.map(str::to_owned).or_else(|| {
        if provider_name.is_none() && base_url.is_some() {
            Some("custom".to_owned())
        } else {
            None
        }
    });
    Ok(Some((validate_provider(name, url, key)?, chosen_model)))
}
fn toml_string(value: &str) -> String {
    serde_json::to_string(value).unwrap_or_default()
}
pub fn codex_configuration_overrides(provider: &ProviderConfiguration) -> Vec<String> {
    let mut out = Vec::new();
    let name = &provider.name;
    for (key, value) in [
        ("model_provider".to_owned(), name.as_str()),
        (format!("model_providers.{name}.name"), name.as_str()),
        (
            format!("model_providers.{name}.base_url"),
            provider.base_url.as_str(),
        ),
    ] {
        out.extend(["-c".to_owned(), format!("{key}={}", toml_string(value))]);
    }
    if let Some(key) = &provider.api_key_env {
        out.extend([
            "-c".to_owned(),
            format!(
                "model_providers.{name}.env_key={}",
                toml_string(key.as_str())
            ),
        ]);
    }
    out
}
pub fn claude_code_environment(
    provider: &ProviderConfiguration,
    env: &EnvMap,
) -> Result<ChildEnvironment, ProviderError> {
    let mut child = ChildEnvironment::new();
    child.insert("ANTHROPIC_BASE_URL", provider.base_url.as_str());
    if let Some(key) = &provider.api_key_env {
        let value = env
            .get(key.as_str())
            .filter(|v| !v.is_empty())
            .ok_or_else(|| ProviderError::MissingApiKey {
                env_var: key.as_str().to_owned(),
            })?;
        child.insert("ANTHROPIC_AUTH_TOKEN", value.as_str());
    }
    if provider
        .api_key_env
        .as_ref()
        .is_none_or(|key| key.as_str() != "ANTHROPIC_API_KEY")
    {
        child.insert("ANTHROPIC_API_KEY", "");
    }
    Ok(child)
}
