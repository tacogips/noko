//! Strict configuration for optional LLM access.
use serde::Deserialize;

/// Supported LLM transports.
#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum LlmMode {
    Acp,
    Command,
    Http,
}

fn default_mode() -> LlmMode {
    LlmMode::Acp
}

/// Settings for a single LLM transport. Secrets are named, never embedded.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct LlmConfig {
    #[serde(default = "default_mode")]
    pub mode: LlmMode,
    pub vendor: Option<String>,
    pub model: Option<String>,
    pub command: Option<Vec<String>>,
    pub endpoint: Option<String>,
    #[serde(alias = "secret_env", alias = "secretEnv", alias = "api_key_env")]
    pub api_key_env: Option<String>,
}

impl LlmConfig {
    /// Decode and validate the optional configuration section.
    pub fn from_document(document: &serde_json::Value) -> Result<Option<Self>, &'static str> {
        let Some(section) = document.get("llm") else {
            return Ok(None);
        };
        let config: Self =
            serde_json::from_value(section.clone()).map_err(|_| "invalid LLM configuration")?;
        let nonempty = |s: &str| !s.trim().is_empty() && !s.chars().any(char::is_control);
        if config.vendor.as_deref().is_some_and(|v| !nonempty(v))
            || config.model.as_deref().is_some_and(|v| !nonempty(v))
            || config
                .command
                .as_ref()
                .is_some_and(|v| v.is_empty() || v.iter().any(|s| !nonempty(s)))
            || config.api_key_env.as_deref().is_some_and(|v| {
                let mut chars = v.chars();
                !chars
                    .next()
                    .is_some_and(|c| c == '_' || c.is_ascii_alphabetic())
                    || !chars.all(|c| c == '_' || c.is_ascii_alphanumeric())
            })
        {
            return Err("invalid LLM configuration");
        }
        match config.mode {
            LlmMode::Http => {
                let endpoint = config
                    .endpoint
                    .as_deref()
                    .ok_or("invalid LLM configuration")?;
                if noko_httpx::validate_endpoint(endpoint).is_err()
                    || config.model.is_none()
                    || config.command.is_some()
                {
                    return Err("invalid LLM configuration");
                }
            }
            LlmMode::Acp | LlmMode::Command if config.endpoint.is_some() => {
                return Err("invalid LLM configuration");
            }
            _ => {}
        }
        Ok(Some(config))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn validates_transport_specific_fields() {
        assert!(LlmConfig::from_document(&json!({})).unwrap().is_none());
        assert_eq!(
            LlmConfig::from_document(&json!({"llm":{}}))
                .unwrap()
                .unwrap()
                .mode,
            LlmMode::Acp
        );
        for value in [
            json!({"llm":{"mode":"invalid"}}),
            json!({"llm":{"unknown":1}}),
            json!({"llm":{"command":[]}}),
            json!({"llm":{"mode":"http","endpoint":"http://user:pass@example.com","model":"x"}}),
            json!({"llm":{"apiKeyEnv":"BAD-NAME"}}),
        ] {
            assert!(LlmConfig::from_document(&value).is_err());
        }
    }

    #[test]
    fn http_endpoint_requires_https_or_loopback_ip_without_url_extras() {
        for endpoint in [
            "https://llm.example/v1/chat",
            "http://127.0.0.1:1234/v1/chat",
            "http://[::1]:1234/v1/chat",
        ] {
            assert!(
                LlmConfig::from_document(
                    &json!({"llm":{"mode":"http","endpoint":endpoint,"model":"x"}})
                )
                .is_ok(),
                "{endpoint}"
            );
        }
        for endpoint in [
            "http://localhost/v1/chat",
            "http://example.com/v1/chat",
            "https://user@example.com/v1/chat",
            "https://@example.com/v1/chat",
            "https://llm.example/v1/chat?token=x",
            "https://llm.example/v1/chat#fragment",
        ] {
            assert!(
                LlmConfig::from_document(
                    &json!({"llm":{"mode":"http","endpoint":endpoint,"model":"x"}})
                )
                .is_err(),
                "{endpoint}"
            );
        }
    }
}
