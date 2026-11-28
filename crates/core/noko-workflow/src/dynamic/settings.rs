//! Nested bounds and allowlists for generated workflows.
use super::DynamicError;
use crate::instance::Backend;
use crate::model::{AuthoredWorkflow, NodeKind, PluginId};
use crate::validate::NodePayloads;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Limits {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_definition_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_nodes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_steps: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub child_max_steps: Option<u64>,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Allow {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node_types: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backends: Option<Vec<Backend>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub models: Option<Vec<String>>,
    #[serde(default, alias = "addons", skip_serializing_if = "Option::is_none")]
    pub plugins: Option<Vec<PluginId>>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OnFailure {
    Return,
    Fail,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limits: Option<Limits>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow: Option<Allow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub on_failure: Option<OnFailure>,
}
impl Settings {
    pub(crate) fn from_attributes(attrs: &Map<String, Value>) -> Result<Self, DynamicError> {
        fn contains_null(value: &Value) -> bool {
            match value {
                Value::Null => true,
                Value::Array(items) => items.iter().any(contains_null),
                Value::Object(items) => items.values().any(contains_null),
                _ => false,
            }
        }
        if attrs.values().any(contains_null) {
            return Err(DynamicError::UnsupportedField);
        }
        let settings: Self = serde_json::from_value(Value::Object(attrs.clone()))
            .map_err(|_| DynamicError::UnsupportedField)?;
        if let Some(limits) = &settings.limits {
            for (value, ceiling) in [
                (limits.max_definition_bytes, 262_144),
                (limits.max_nodes, 32),
                (limits.max_steps, 64),
                (limits.child_max_steps, 256),
            ] {
                if value.is_some_and(|n| n == 0 || n > ceiling) {
                    return Err(DynamicError::InvalidLimit);
                }
            }
        }
        if settings
            .allow
            .as_ref()
            .and_then(|allow| allow.node_types.as_ref())
            .is_some_and(|types| {
                types.iter().any(|kind| {
                    !matches!(
                        kind.as_str(),
                        "agent" | "command" | "container" | "sleep" | "user-action" | "plugin"
                    )
                })
            })
        {
            return Err(DynamicError::UnsupportedField);
        }
        if settings
            .allow
            .as_ref()
            .and_then(|allow| allow.models.as_ref())
            .is_some_and(|models| models.iter().any(|model| model.trim().is_empty()))
        {
            return Err(DynamicError::UnsupportedField);
        }
        Ok(settings)
    }
    /// Runtime child session step budget; execution is enforced by the runner.
    pub fn child_step_budget(&self) -> u64 {
        self.limits
            .as_ref()
            .and_then(|limits| limits.child_max_steps)
            .unwrap_or(32)
    }
    pub(super) fn node_limit(&self) -> u64 {
        self.limits
            .as_ref()
            .and_then(|limits| limits.max_nodes)
            .unwrap_or(8)
    }
}
/// Validate a generated workflow and resolved payloads against declared nested bounds and explicit allowlists.
pub fn check_envelope(
    settings: &Settings,
    raw: &Value,
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    parent: &super::ParentConstraints,
) -> Result<(), DynamicError> {
    let limits = settings.limits.clone().unwrap_or_default();
    let definition = serde_json::json!({"workflow": raw, "nodePayloads": payloads});
    if serde_json::to_vec(&definition)
        .map_err(|_| DynamicError::InvalidLimit)?
        .len() as u64
        > limits.max_definition_bytes.unwrap_or(65_536)
    {
        return Err(DynamicError::DefinitionBytesExceeded);
    }
    if workflow.steps.as_ref().map_or(0, Vec::len) as u64 > limits.max_steps.unwrap_or(16) {
        return Err(DynamicError::StepsExceeded);
    }
    let default_allow = Allow::default();
    let allow = settings.allow.as_ref().unwrap_or(&default_allow);
    let default_types = vec!["agent".to_owned()];
    let types = allow.node_types.as_ref().unwrap_or(&default_types);
    let backends = allow.backends.as_ref().unwrap_or(&parent.parent_backends);
    let models = allow.models.as_ref().unwrap_or(&parent.parent_models);
    let empty_plugins = Vec::new();
    let plugins = allow.plugins.as_ref().unwrap_or(&empty_plugins);
    for node in workflow.nodes.iter().chain(&workflow.node_registry) {
        let payload = payloads.get(&node.id);
        let kind = match &node.kind {
            NodeKind::Agent(_) => Some("agent"),
            NodeKind::Command(_) => Some("command"),
            NodeKind::Container(_) => Some("container"),
            NodeKind::Sleep(_) => Some("sleep"),
            NodeKind::Plugin(_) => Some("plugin"),
            NodeKind::Projection(_) => Some("user-action"),
            NodeKind::Registry(registry) if registry.plugin.is_some() => Some("plugin"),
            NodeKind::Registry(_) => payload
                .and_then(|p| p.get("nodeType"))
                .and_then(Value::as_str)
                .or_else(|| {
                    payload
                        .and_then(|p| p.get("executionBackend"))
                        .map(|_| "agent")
                }),
        };
        let payload_kind = payload
            .and_then(|p| p.get("nodeType"))
            .and_then(Value::as_str)
            .map(|kind| if kind == "addon" { "plugin" } else { kind });
        if payload_kind.is_some() && payload_kind != kind {
            return Err(DynamicError::DisallowedNodeType);
        }
        if kind.is_none_or(|kind| !types.iter().any(|allowed| allowed == kind)) {
            return Err(DynamicError::DisallowedNodeType);
        }
        let attributes = match &node.kind {
            NodeKind::Agent(node) => Some(&node.attributes),
            NodeKind::Command(node) => Some(&node.attributes),
            NodeKind::Container(node) => Some(&node.attributes),
            NodeKind::Sleep(node) => Some(&node.attributes),
            NodeKind::Projection(node) => Some(&node.attributes),
            NodeKind::Plugin(node) => Some(&node.attributes),
            NodeKind::Registry(_) => None,
        };
        if kind == Some("agent") {
            let value = payload
                .and_then(|p| p.get("executionBackend"))
                .or_else(|| attributes.and_then(|a| a.get("backend")))
                .ok_or(DynamicError::DisallowedBackend)?;
            let backend = serde_json::from_value::<Backend>(value.clone())
                .map_err(|_| DynamicError::DisallowedBackend)?;
            if !backends.contains(&backend) {
                return Err(DynamicError::DisallowedBackend);
            }
        }
        if kind == Some("agent") {
            let model = payload
                .and_then(|p| p.get("model"))
                .or_else(|| attributes.and_then(|a| a.get("model")))
                .and_then(Value::as_str)
                .ok_or(DynamicError::DisallowedModel)?;
            if !models.iter().any(|item| item == model) {
                return Err(DynamicError::DisallowedModel);
            }
        }
        let plugin = match &node.kind {
            NodeKind::Plugin(plugin) => Some(plugin),
            NodeKind::Registry(registry) => registry.plugin.as_ref(),
            _ => None,
        };
        if let Some(plugin) = plugin
            && !plugins.contains(&plugin.plugin_id)
        {
            return Err(DynamicError::DisallowedPlugin);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn nested_limits_and_explicit_allowlists() {
        let policy: super::super::DynamicPolicy = serde_json::from_value(json!({"allowedWorkflows":["w"], "limits":{"maxNodes":2,"maxSteps":1,"maxDefinitionBytes":2000}, "allow":{"nodeTypes":["agent"],"backends":["codex-agent"],"models":["m"],"plugins":[]}})).unwrap();
        let settings = Settings::from_attributes(&policy.attributes).unwrap();
        let raw = json!({"id":"w", "nodes":[{"id":"n","kind":"agent"}]});
        let workflow: AuthoredWorkflow = serde_json::from_value(raw.clone()).unwrap();
        let payloads = NodePayloads::from([(
            crate::model::NodeId::new("n").unwrap(),
            json!({"executionBackend":"codex-agent", "model":"m"}),
        )]);
        let parent = super::super::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![],
            parent_models: vec![],
            node_timeout_ms: None,
            max_loop_iterations: None,
        };
        assert!(check_envelope(&settings, &raw, &workflow, &payloads, &parent).is_ok());
        let denied = NodePayloads::from([(
            crate::model::NodeId::new("n").unwrap(),
            json!({"executionBackend":"cursor-cli-agent"}),
        )]);
        assert_eq!(
            check_envelope(&settings, &raw, &workflow, &denied, &parent),
            Err(DynamicError::DisallowedBackend)
        );
        assert!(
            Settings::from_attributes(json!({"limits":{"maxNodes":33}}).as_object().unwrap())
                .is_err()
        );
        assert!(
            Settings::from_attributes(
                json!({"allow":{"nodeTypes":["unknown"]}})
                    .as_object()
                    .unwrap()
            )
            .is_err()
        );
    }
    #[test]
    fn omitted_allowlists_inherit_parent_and_default_to_agents_only() {
        let parent = super::super::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![Backend::CodexAgent],
            parent_models: vec!["inherited".into()],
            node_timeout_ms: None,
            max_loop_iterations: None,
        };
        let raw = json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}]});
        let workflow: AuthoredWorkflow = serde_json::from_value(raw.clone()).unwrap();
        let id = crate::model::NodeId::new("n").unwrap();
        let payload = |backend, model| {
            NodePayloads::from([(
                id.clone(),
                json!({"executionBackend":backend, "model":model}),
            )])
        };
        let settings = Settings::default();
        assert_eq!(settings.child_step_budget(), 32);
        assert!(
            check_envelope(
                &settings,
                &raw,
                &workflow,
                &payload("codex-agent", "inherited"),
                &parent
            )
            .is_ok()
        );
        assert_eq!(
            check_envelope(
                &settings,
                &raw,
                &workflow,
                &payload("claude-code-agent", "inherited"),
                &parent
            ),
            Err(DynamicError::DisallowedBackend)
        );
        assert_eq!(
            check_envelope(
                &settings,
                &raw,
                &workflow,
                &payload("codex-agent", "other"),
                &parent
            ),
            Err(DynamicError::DisallowedModel)
        );
        let mismatched = NodePayloads::from([(
            id.clone(),
            json!({"nodeType":"command", "executionBackend":"codex-agent", "model":"inherited"}),
        )]);
        assert_eq!(
            check_envelope(&settings, &raw, &workflow, &mismatched, &parent),
            Err(DynamicError::DisallowedNodeType)
        );
        let command_raw = json!({"id":"w", "nodes":[{"id":"n", "kind":"command"}]});
        let command: AuthoredWorkflow = serde_json::from_value(command_raw.clone()).unwrap();
        assert_eq!(
            check_envelope(
                &settings,
                &command_raw,
                &command,
                &NodePayloads::new(),
                &parent
            ),
            Err(DynamicError::DisallowedNodeType)
        );
        let explicit = Settings::from_attributes(json!({"allow":{"nodeTypes":["agent"], "backends":[], "models":["inherited"]}, "limits":{"childMaxSteps":3}}).as_object().unwrap()).unwrap();
        assert_eq!(explicit.child_step_budget(), 3);
        assert_eq!(
            check_envelope(
                &explicit,
                &raw,
                &workflow,
                &payload("codex-agent", "inherited"),
                &parent
            ),
            Err(DynamicError::DisallowedBackend)
        );
        assert!(
            Settings::from_attributes(json!({"allow":{"models":null}}).as_object().unwrap())
                .is_err()
        );
    }
}
