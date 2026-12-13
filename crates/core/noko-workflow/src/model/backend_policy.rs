//! Backend selection policy and conflict checks.
use crate::instance::Backend;
use serde::ser::SerializeSeq;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BackendPolicy {
    pub allowed: Vec<Backend>,
    pub preferred: Vec<Backend>,
    #[serde(
        serialize_with = "serialize_models",
        deserialize_with = "deserialize_models"
    )]
    pub model_by_backend: BTreeMap<Backend, String>,
}
fn serialize_models<S: Serializer>(
    models: &BTreeMap<Backend, String>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    let mut seq = serializer.serialize_seq(Some(models.len() * 2))?;
    let mut pairs: Vec<_> = models.iter().collect();
    pairs.sort_by_key(|(backend, _)| match backend {
        Backend::CodexAgent => "codex-agent",
        Backend::ClaudeCodeAgent => "claude-code-agent",
        Backend::CursorCliAgent => "cursor-cli-agent",
        Backend::KiroAcpAgent => "kiro-acp-agent",
        Backend::MuseAcpAgent => "muse-acp-agent",
        Backend::OpenCodeAcpAgent => "opencode-acp-agent",
        Backend::PiRpcAgent => "pi-rpc-agent",
        Backend::AntigravityAgent => "antigravity-agent",
        Backend::OpenAi => "official/openai-sdk",
        Backend::Anthropic => "official/anthropic-sdk",
        Backend::Gemini => "official/gemini-sdk",
        Backend::Cursor => "official/cursor-sdk",
    });
    for (backend, model) in pairs {
        seq.serialize_element(backend)?;
        seq.serialize_element(model)?;
    }
    seq.end()
}
fn deserialize_models<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<BTreeMap<Backend, String>, D::Error> {
    use serde::de::Error;
    let values = Vec::<Value>::deserialize(deserializer)?;
    if values.len() % 2 != 0 {
        return Err(D::Error::custom(
            "modelByBackend must contain key/value pairs",
        ));
    }
    let mut models = BTreeMap::new();
    for pair in values.as_chunks::<2>().0 {
        let backend = serde_json::from_value(pair[0].clone()).map_err(D::Error::custom)?;
        let model = serde_json::from_value(pair[1].clone()).map_err(D::Error::custom)?;
        models.insert(backend, model);
    }
    Ok(models)
}
impl BackendPolicy {
    /// Validate policy shape and its relationship to an optional backend pin and shared model.
    pub fn valid(&self, pinned: bool, model: Option<&str>) -> bool {
        let allowed: BTreeSet<_> = self.allowed.iter().collect();
        let preferred: BTreeSet<_> = self.preferred.iter().collect();
        !pinned
            && !allowed.is_empty()
            && allowed.len() == self.allowed.len()
            && preferred.len() == self.preferred.len()
            && preferred.is_subset(&allowed)
            && self
                .model_by_backend
                .iter()
                .all(|(backend, model)| allowed.contains(backend) && !model.trim().is_empty())
            && (self.model_by_backend.is_empty() || model.is_none_or(|m| m.trim().is_empty()))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn backend_policy_constraints() {
        let p: BackendPolicy = serde_json::from_value(json!({"allowed":["codex-agent"],"preferred":["codex-agent"],"modelByBackend":["codex-agent","model"]})).unwrap();
        let sorted: BackendPolicy = serde_json::from_value(json!({"allowed":["opencode-acp-agent", "muse-acp-agent", "kiro-acp-agent"], "preferred":[], "modelByBackend":["opencode-acp-agent","o", "museAcpAgent","m", "kiro-acp-agent","k"]})).unwrap();
        assert_eq!(
            serde_json::to_value(sorted).unwrap()["modelByBackend"],
            json!([
                "kiro-acp-agent",
                "k",
                "muse-acp-agent",
                "m",
                "opencode-acp-agent",
                "o"
            ])
        );
        assert!(p.valid(false, None));
        assert!(!p.valid(true, None));
        assert!(!p.valid(false, Some("shared")));
        assert!(
            serde_json::from_value::<BackendPolicy>(
                json!({"allowed":["codex-agent"],"preferred":[],"modelByBackend":["codex-agent"]})
            )
            .is_err()
        );
    }
    #[test]
    fn model_pairs_use_canonical_backend_order() {
        let policy: BackendPolicy = serde_json::from_value(json!({"allowed":["codex-agent", "claude-code-agent"], "preferred":[], "modelByBackend":["codex-agent","a","claude-code-agent","b"]})).unwrap();
        assert_eq!(
            serde_json::to_value(policy).unwrap()["modelByBackend"],
            json!(["claude-code-agent", "b", "codex-agent", "a"])
        );
    }
    #[test]
    fn antigravity_backend_wire_name_sorts_first() {
        let policy: BackendPolicy = serde_json::from_value(json!({"allowed":["codex-agent", "antigravity-agent"], "preferred":[], "modelByBackend":["codex-agent","a","antigravity-agent","b"]})).unwrap();
        assert_eq!(
            serde_json::to_value(policy).unwrap()["modelByBackend"],
            json!(["antigravity-agent", "b", "codex-agent", "a"])
        );
    }
}
