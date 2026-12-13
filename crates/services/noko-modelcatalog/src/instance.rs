use crate::{ApiWire, CatalogError, DecisionEngine, ExecutionBackend, ProviderKind};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct ProviderId(String);
impl ProviderId {
    pub fn parse(value: &str) -> Result<Self, CatalogError> {
        let bytes = value.as_bytes();
        if bytes.is_empty()
            || bytes.len() > 64
            || !bytes[0].is_ascii_lowercase() && !bytes[0].is_ascii_digit()
            || !bytes.iter().all(|b| {
                b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'/' | b'_' | b'-')
            })
        {
            return Err(CatalogError::Validation("provider_instance_invalid"));
        }
        if ExecutionBackend::ALL.iter().any(|b| b.id() == value) {
            return Err(CatalogError::Validation("provider_instance_reserved"));
        }
        Ok(Self(value.to_owned()))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl TryFrom<String> for ProviderId {
    type Error = CatalogError;
    fn try_from(v: String) -> Result<Self, Self::Error> {
        Self::parse(&v)
    }
}
impl From<ProviderId> for String {
    fn from(v: ProviderId) -> Self {
        v.0
    }
}
impl std::fmt::Display for ProviderId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct EnvVarName(String);
impl EnvVarName {
    pub fn parse(value: &str) -> Result<Self, CatalogError> {
        let b = value.as_bytes();
        if b.is_empty()
            || !(b[0].is_ascii_uppercase() || b[0] == b'_')
            || !b
                .iter()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || *c == b'_')
        {
            return Err(CatalogError::Validation("env_var_invalid"));
        }
        Ok(Self(value.to_owned()))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl TryFrom<String> for EnvVarName {
    type Error = CatalogError;
    fn try_from(v: String) -> Result<Self, Self::Error> {
        Self::parse(&v)
    }
}
impl From<EnvVarName> for String {
    fn from(v: EnvVarName) -> Self {
        v.0
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomModel {
    pub id: String,
    pub label: String,
    pub options: BTreeMap<String, String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInstance {
    pub id: ProviderId,
    pub driver: ExecutionBackend,
    #[serde(default)]
    pub label: Option<String>,
    pub kind: ProviderKind,
    pub env: Vec<EnvVarName>,
    pub custom_models: Vec<CustomModel>,
}
impl ProviderInstance {
    pub fn validate(&self) -> Result<(), CatalogError> {
        ProviderId::parse(self.id.as_str())?;
        for name in &self.env {
            EnvVarName::parse(name.as_str())?;
        }
        if let ProviderKind::ApiKey { api_key_env, .. }
        | ProviderKind::DecisionEngine { api_key_env, .. } = &self.kind
        {
            EnvVarName::parse(api_key_env.as_str())?;
        }
        if self.label.as_ref().is_some_and(|v| v.trim().is_empty())
            || self.custom_models.iter().any(|m| m.id.trim().is_empty())
        {
            return Err(CatalogError::Validation("provider_label_or_model_invalid"));
        }
        if self.custom_models.iter().any(|m| m.id == "default") {
            return Err(CatalogError::Validation("custom_model_default"));
        }
        let mut model_ids = BTreeSet::new();
        if self.custom_models.iter().any(|m| !model_ids.insert(&m.id)) {
            return Err(CatalogError::Validation("custom_model_duplicate"));
        }
        let compatible = matches!(
            (&self.driver, &self.kind),
            (
                ExecutionBackend::ClaudeCode
                    | ExecutionBackend::Codex
                    | ExecutionBackend::Antigravity,
                ProviderKind::CliAgent { .. }
            ) | (
                ExecutionBackend::CursorAcp
                    | ExecutionBackend::KiroAcp
                    | ExecutionBackend::MuseAcp
                    | ExecutionBackend::OpenCodeAcp
                    | ExecutionBackend::PiRpc,
                ProviderKind::AcpAgent { .. }
            ) | (
                ExecutionBackend::OpenAi,
                ProviderKind::ApiKey {
                    wire: ApiWire::OpenAiChat,
                    ..
                }
            ) | (
                ExecutionBackend::Anthropic,
                ProviderKind::ApiKey {
                    wire: ApiWire::AnthropicMessages,
                    ..
                }
            ) | (
                ExecutionBackend::Gemini,
                ProviderKind::ApiKey {
                    wire: ApiWire::GeminiGenerate,
                    ..
                }
            ) | (
                ExecutionBackend::OpenRouter,
                ProviderKind::ApiKey {
                    wire: ApiWire::OpenRouterChat,
                    ..
                }
            ) | (
                ExecutionBackend::OpenRouter,
                ProviderKind::DecisionEngine {
                    engine: DecisionEngine::OpenRouterDecisions,
                    ..
                }
            ) | (
                ExecutionBackend::TypeSafe,
                ProviderKind::DecisionEngine {
                    engine: DecisionEngine::TypeSafe,
                    ..
                }
            )
        );
        if !compatible {
            return Err(CatalogError::Validation("provider_kind_mismatch"));
        }
        Ok(())
    }
}
