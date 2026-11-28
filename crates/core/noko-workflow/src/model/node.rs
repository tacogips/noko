//! Authored node variants.

use super::PluginId;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

macro_rules! node_payload {
    ($name:ident) => {
        #[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        pub struct $name {
            #[serde(flatten)]
            pub attributes: Map<String, Value>,
        }
    };
}
node_payload!(AgentNode);
node_payload!(CommandNode);
node_payload!(ContainerNode);
node_payload!(ProjectionNode);
node_payload!(SleepNode);

/// Plugin action reference and retained node-specific configuration.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginNode {
    #[serde(alias = "addonId", alias = "name")]
    pub plugin_id: PluginId,
    #[serde(flatten)]
    pub attributes: Map<String, Value>,
}

/// Workflow registry classification, distinct from executable node type.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RegistryKind {
    Task,
    BranchJudge,
    LoopJudge,
    Input,
    Output,
}

/// Cross-workflow node source.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SharedNodeRef {
    pub workflow_id: super::WorkflowId,
    pub node_id: super::NodeId,
}

/// Unresolved external registry entry. Host-supplied payloads determine executable type.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RegistryNode {
    #[serde(skip)]
    pub attributes: Map<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registry_kind: Option<RegistryKind>,
    #[serde(default, alias = "addon", skip_serializing_if = "Option::is_none")]
    pub plugin: Option<PluginNode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node_ref: Option<SharedNodeRef>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution: Option<RegistryExecution>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repeat: Option<RegistryRepeat>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub required_environment: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub input_filters: Vec<crate::inputfilter::InputFilter>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub memories: Vec<super::MemoryDeclaration>,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RegistryExecution {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision_by: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RegistryRepeat {
    #[serde(rename = "while")]
    pub condition: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub restart_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_iterations: Option<i64>,
}

/// Node variant, with deserialization-only compatibility for the legacy kind.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum NodeKind {
    Agent(AgentNode),
    Command(CommandNode),
    Container(ContainerNode),
    #[serde(alias = "addon")]
    Plugin(PluginNode),
    Projection(ProjectionNode),
    Sleep(SleepNode),
    /// External registry entry whose concrete payload is supplied by the host.
    Registry(Box<RegistryNode>),
}

#[cfg(test)]
mod registry_tests {
    use crate::model::{AuthoredWorkflow, WorkflowDefinition};
    use crate::plugin::{PluginCatalog, ValidationContext};
    use crate::validate::{DefaultValidator, NodePayloads, validate_raw_value};
    use serde_json::json;
    #[test]
    fn registry_references_round_trip_and_require_payloads() {
        assert!(
            serde_json::from_value::<AuthoredWorkflow>(
                json!({"id":"w", "nodeRegistry":[{"id":"n", "kind":"registry"}]})
            )
            .is_err()
        );
        let input = json!({"id":"w", "nodeRegistry":[{"id":"n", "kind":"task", "nodeFile":"nodes/n.json", "requiredEnvironment":["TOKEN"]}], "steps":[{"id":"s", "nodeId":"n"}]});
        assert!(validate_raw_value(&input).is_ok());
        let source: AuthoredWorkflow = serde_json::from_value(input.clone()).unwrap();
        let wire = serde_json::to_value(&source).unwrap();
        assert_eq!(wire["nodeRegistry"], input["nodeRegistry"]);
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            DefaultValidator
                .validate(definition.clone(), &context)
                .is_err()
        );
        for value in [json!({}), json!({"nodeType":"plugin"})] {
            let unresolved = NodePayloads::from([(crate::model::NodeId::new("n").unwrap(), value)]);
            assert!(
                DefaultValidator
                    .validate_with_payloads(definition.clone(), &unresolved, &context)
                    .is_err()
            );
        }
        let payloads = NodePayloads::from([(
            crate::model::NodeId::new("n").unwrap(),
            json!({"id":"n", "nodeType":"agent"}),
        )]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition, &payloads, &context)
                .is_ok()
        );
        let ambiguous: AuthoredWorkflow = serde_json::from_value(json!({"id":"w", "nodeRegistry":[{"id":"n", "nodeFile":"n.json", "nodeRef":{"workflowId":"other", "nodeId":"x"}}], "steps":[{"id":"s", "nodeId":"n"}]})).unwrap();
        assert!(crate::validate::validate_authored_typed(&ambiguous).is_err());
        assert!(validate_raw_value(&json!({"id":"w", "nodeRegistry":[{"id":"n", "nodeRef":{"workflowId":"other", "nodeId":"x", "unexpected":true}}]})).is_err());
        let shared: AuthoredWorkflow = serde_json::from_value(json!({"id":"w", "nodeRegistry":[{"id":"n", "nodeRef":{"workflowId":"other", "nodeId":"x"}}]})).unwrap();
        assert_eq!(
            serde_json::to_value(shared).unwrap()["nodeRegistry"][0]["nodeRef"],
            json!({"workflowId":"other", "nodeId":"x"})
        );
    }
    #[test]
    fn classified_registry_plugin_binds_trusted_catalog() {
        use crate::model::PluginId;
        let input = json!({"id":"w", "nodeRegistry":[{"id":"n", "kind":"task", "addon":{"name":"vemna/example"}}], "steps":[{"id":"s", "nodeId":"n"}]});
        assert!(validate_raw_value(&input).is_ok());
        let source: AuthoredWorkflow = serde_json::from_value(input).unwrap();
        let encoded = serde_json::to_value(&source).unwrap();
        assert_eq!(
            encoded["nodeRegistry"][0]["plugin"]["pluginId"],
            "noko/example"
        );
        assert!(encoded["nodeRegistry"][0].get("addon").is_none());
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let empty = PluginCatalog::default();
        assert!(
            DefaultValidator
                .validate(
                    definition.clone(),
                    &ValidationContext {
                        catalog: &empty,
                        actions: &[]
                    }
                )
                .is_err()
        );
        let catalog = PluginCatalog {
            allowed: std::collections::BTreeSet::from([PluginId::new("noko/example").unwrap()]),
        };
        let result = DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap();
        assert!(result.steps[0].plugin_target.is_some());
    }
}
