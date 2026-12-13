//! Instance and run node patch resolution.
pub mod configuration;
pub mod sandbox;
use sandbox::Sandbox;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use thiserror::Error;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Backend {
    CodexAgent,
    ClaudeCodeAgent,
    CursorCliAgent,
    #[serde(alias = "kiroAcpAgent")]
    KiroAcpAgent,
    #[serde(rename = "opencode-acp-agent", alias = "opencodeAcpAgent")]
    OpenCodeAcpAgent,
    #[serde(alias = "museAcpAgent")]
    MuseAcpAgent,
    #[serde(alias = "piRpcAgent")]
    PiRpcAgent,
    AntigravityAgent,
    #[serde(rename = "official/openai-sdk")]
    OpenAi,
    #[serde(rename = "official/anthropic-sdk")]
    Anthropic,
    #[serde(rename = "official/gemini-sdk")]
    Gemini,
    #[serde(rename = "official/cursor-sdk")]
    Cursor,
}
impl Backend {
    fn cli(&self) -> bool {
        matches!(
            self,
            Self::CodexAgent
                | Self::ClaudeCodeAgent
                | Self::CursorCliAgent
                | Self::KiroAcpAgent
                | Self::OpenCodeAcpAgent
                | Self::MuseAcpAgent
                | Self::PiRpcAgent
                | Self::AntigravityAgent
        )
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AgentSandbox {
    ReadOnly,
    WorkspaceWrite,
    DangerFullAccess,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Effort {
    Low,
    Medium,
    High,
    Xhigh,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NodePatch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_backend: Option<Backend>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_sandbox: Option<AgentSandbox>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox: Option<Sandbox>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<Effort>,
}
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PatchError {
    #[error("invalid node patch: {0}")]
    Invalid(String),
    #[error("unknown node: {0}")]
    UnknownNode(String),
    #[error("model is frozen for node: {0}")]
    FrozenModel(String),
}
impl NodePatch {
    /// Strictly decode an external patch and validate its sandbox.
    pub fn decode(value: Value) -> Result<Self, PatchError> {
        let map = value
            .as_object()
            .ok_or_else(|| PatchError::Invalid("expected object".into()))?;
        if map.values().any(Value::is_null) {
            return Err(PatchError::Invalid("null field".into()));
        }
        let mut patch: Self =
            serde_json::from_value(value).map_err(|e| PatchError::Invalid(e.to_string()))?;
        if let Some(model) = &mut patch.model {
            *model = model.trim().to_owned();
            if model.is_empty() {
                return Err(PatchError::Invalid("empty model".into()));
            }
        }
        if let Some(sandbox) = &patch.sandbox {
            sandbox
                .validate()
                .map_err(|e| PatchError::Invalid(e.into()))?;
        }
        Ok(patch)
    }
    /// Overlay set fields from a later patch.
    pub fn merge(&self, later: &Self) -> Self {
        Self {
            execution_backend: later
                .execution_backend
                .clone()
                .or_else(|| self.execution_backend.clone()),
            agent_sandbox: later
                .agent_sandbox
                .clone()
                .or_else(|| self.agent_sandbox.clone()),
            sandbox: later.sandbox.clone().or_else(|| self.sandbox.clone()),
            model: later.model.clone().or_else(|| self.model.clone()),
            effort: later.effort.clone().or_else(|| self.effort.clone()),
        }
    }
}
/// Apply patches atomically to cloned node payloads.
pub fn apply_node_patches(
    patches: &BTreeMap<String, NodePatch>,
    payloads: &BTreeMap<String, Value>,
) -> Result<BTreeMap<String, Value>, PatchError> {
    let mut result = payloads.clone();
    for (id, patch) in patches {
        let payload = result
            .get_mut(id)
            .ok_or_else(|| PatchError::UnknownNode(id.clone()))?;
        let object = payload
            .as_object_mut()
            .ok_or_else(|| PatchError::Invalid("payload must be an object".into()))?;
        if let Some(backend) = &patch.execution_backend {
            insert(object, "executionBackend", backend)?;
            if !backend.cli() && patch.agent_sandbox.is_none() {
                object.remove("agentSandbox");
            }
        }
        if let Some(mode) = &patch.agent_sandbox {
            insert(object, "agentSandbox", mode)?;
        }
        if let Some(sandbox) = &patch.sandbox {
            sandbox
                .validate()
                .map_err(|e| PatchError::Invalid(e.into()))?;
            insert(object, "sandbox", sandbox)?;
        }
        if let Some(model) = &patch.model {
            let model = model.trim();
            if model.is_empty() {
                return Err(PatchError::Invalid("empty model".into()));
            }
            if object.get("modelFreeze").and_then(Value::as_bool) == Some(true)
                && object.get("model").and_then(Value::as_str) != Some(model)
            {
                return Err(PatchError::FrozenModel(id.clone()));
            }
            object.insert("model".into(), Value::String(model.into()));
        }
        if let Some(effort) = &patch.effort {
            insert(object, "effort", effort)?;
        }
    }
    Ok(result)
}
fn insert<T: Serialize>(
    object: &mut Map<String, Value>,
    key: &str,
    value: &T,
) -> Result<(), PatchError> {
    object.insert(
        key.into(),
        serde_json::to_value(value).map_err(|e| PatchError::Invalid(e.to_string()))?,
    );
    Ok(())
}
/// Apply named-instance patches, then run patches.
pub fn resolve_patches(
    instance: &BTreeMap<String, NodePatch>,
    run: &BTreeMap<String, NodePatch>,
    payloads: &BTreeMap<String, Value>,
) -> Result<BTreeMap<String, Value>, PatchError> {
    apply_node_patches(run, &apply_node_patches(instance, payloads)?)
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn layered_patches_and_admission() {
        for wire in ["muse-acp-agent", "museAcpAgent"] {
            let patch = NodePatch::decode(json!({"executionBackend":wire})).unwrap();
            assert_eq!(patch.execution_backend, Some(Backend::MuseAcpAgent));
            assert_eq!(
                serde_json::to_value(&patch).unwrap()["executionBackend"],
                "muse-acp-agent"
            );
            let source = BTreeMap::from([("n".into(), json!({"agentSandbox":"read-only"}))]);
            let patches = BTreeMap::from([("n".into(), patch)]);
            assert_eq!(
                apply_node_patches(&patches, &source).unwrap()["n"]["agentSandbox"],
                "read-only"
            );
        }
        let payloads = BTreeMap::from([(
            "n".into(),
            json!({"model":"old", "agentSandbox":"read-only"}),
        )]);
        let first = BTreeMap::from([(
            "n".into(),
            NodePatch::decode(
                json!({"model":" first ","sandbox":{"backend":"container","ephemeralHome":true}}),
            )
            .unwrap(),
        )]);
        let second = BTreeMap::from([(
            "n".into(),
            NodePatch::decode(json!({"model":"second","executionBackend":"official/openai-sdk"}))
                .unwrap(),
        )]);
        let result = resolve_patches(&first, &second, &payloads).unwrap();
        assert_eq!(result["n"]["model"], "second");
        assert!(result["n"].get("agentSandbox").is_none());
        assert_eq!(payloads["n"]["model"], "old");
        assert!(NodePatch::decode(json!({"sandbox":{"backend":"container","ephemeralHome":true,"writePaths":["/tmp"]}})).is_err());
        assert!(NodePatch::decode(json!({"sandbox":{"readPaths":["/"]}})).is_err());
        assert!(NodePatch::decode(json!({"model":" "})).is_err());
        assert!(apply_node_patches(&first, &BTreeMap::new()).is_err());
        let frozen = BTreeMap::from([("n".into(), json!({"model":"old", "modelFreeze":true}))]);
        assert!(matches!(
            apply_node_patches(&first, &frozen),
            Err(PatchError::FrozenModel(_))
        ));
    }
    #[test]
    fn patched_payload_is_validated_at_workflow_boundary() {
        use crate::model::{NodeId, WorkflowDefinition};
        use crate::plugin::{PluginCatalog, ValidationContext};
        use crate::validate::{DefaultValidator, NodePayloads};
        let source =
            serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let payloads = BTreeMap::from([("n".into(), json!({"model":"base", "modelFreeze":false}))]);
        let patches = BTreeMap::from([(
            "n".into(),
            NodePatch::decode(json!({"effort":"high", "sandbox":{"readPaths":["/tmp"]}})).unwrap(),
        )]);
        let patched = apply_node_patches(&patches, &payloads).unwrap();
        let payloads = NodePayloads::from([(NodeId::new("n").unwrap(), patched["n"].clone())]);
        let catalog = PluginCatalog::default();
        assert!(
            DefaultValidator
                .validate_with_payloads(
                    definition,
                    &payloads,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[]
                    }
                )
                .is_ok()
        );
    }
}
