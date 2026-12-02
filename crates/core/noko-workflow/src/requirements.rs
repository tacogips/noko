//! Workflow capability requirements.

use crate::model::{TransitionTarget, WorkflowDefinition};

/// Environment variable names declared by the workflow.
#[must_use]
pub fn required_environment(def: &WorkflowDefinition) -> &[String] {
    &def.authored().required_environment
}

/// Invalid or excessive required environment names.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("invalid required environment name")]
pub struct InvalidEnvironmentName;

/// Aggregate declared environment names without reading process environment.
pub fn environment_names(
    definition: &WorkflowDefinition,
    payloads: &crate::validate::NodePayloads,
    selected: Option<&std::collections::BTreeSet<crate::model::NodeId>>,
) -> Result<Vec<String>, InvalidEnvironmentName> {
    use serde_json::Value;
    let included = |id: &crate::model::NodeId| selected.is_none_or(|ids| ids.contains(id));
    let mut names = definition.authored().required_environment.clone();
    for node in definition
        .authored()
        .nodes
        .iter()
        .chain(&definition.authored().node_registry)
    {
        if !included(&node.id) {
            continue;
        }
        let plugin = match &node.kind {
            crate::model::NodeKind::Registry(registry) => {
                names.extend(registry.required_environment.clone());
                registry.plugin.as_ref()
            }
            crate::model::NodeKind::Plugin(plugin) => Some(plugin),
            _ => None,
        };
        if let Some(env) = plugin
            .and_then(|plugin| plugin.attributes.get("env"))
            .and_then(Value::as_object)
        {
            for binding in env.values() {
                if binding.get("required").and_then(Value::as_bool) != Some(false)
                    && let Some(source) = binding.get("fromEnv").and_then(Value::as_str)
                {
                    names.push(source.to_owned());
                }
            }
        }
    }
    for (id, payload) in payloads {
        if !included(id) {
            continue;
        }
        if let Some(values) = payload.get("requiredEnvironment").and_then(Value::as_array) {
            for value in values {
                names.push(value.as_str().ok_or(InvalidEnvironmentName)?.to_owned());
            }
        }
        if let Some(bindings) = payload.get("agentEnvironment").and_then(Value::as_object) {
            for binding in bindings.values() {
                if binding.get("required").and_then(Value::as_bool) == Some(true)
                    && let Some(source) = binding.get("fromEnv").and_then(Value::as_str)
                {
                    names.push(source.to_owned());
                }
            }
        }
        if let Some(source) = payload.get("apiKeyEnvironment") {
            names.push(source.as_str().ok_or(InvalidEnvironmentName)?.to_owned());
        }
    }
    if names.len() > 4096
        || names.iter().any(|name| {
            name.len() > 128
                || !name
                    .bytes()
                    .next()
                    .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
                || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        })
    {
        return Err(InvalidEnvironmentName);
    }
    names.sort();
    names.dedup();
    Ok(names)
}

/// Backends named directly by authored workflow nodes or registry entries.
#[must_use]
pub fn required_backends(def: &WorkflowDefinition) -> std::collections::BTreeSet<String> {
    def.authored()
        .nodes
        .iter()
        .chain(&def.authored().node_registry)
        .filter_map(|node| {
            let attrs = match &node.kind {
                crate::model::NodeKind::Agent(value) => &value.attributes,
                crate::model::NodeKind::Command(value) => &value.attributes,
                crate::model::NodeKind::Container(value) => &value.attributes,
                crate::model::NodeKind::Plugin(value) => &value.attributes,
                crate::model::NodeKind::Projection(value) => &value.attributes,
                crate::model::NodeKind::Sleep(value) => &value.attributes,
                crate::model::NodeKind::Registry(value) => &value.attributes,
            };
            attrs
                .get("backend")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned)
        })
        .collect()
}

/// A workflow capability unavailable to the current runner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Requirement {
    LiveCrossWorkflow,
}

/// Report unsupported workflow capabilities in deterministic order.
///
/// External fanout admission is enforced before session creation by
/// noko-runner's trusted callee resolver gate, which fails closed when no
/// resolver is installed.
#[must_use]
pub fn unsupported_features(
    def: &WorkflowDefinition,
    supports_live_cross_workflow: bool,
) -> Vec<Requirement> {
    if supports_live_cross_workflow {
        return Vec::new();
    }
    if def.transitions().iter().any(|transition| {
        matches!(
            &transition.target,
            TransitionTarget::CrossWorkflow { .. } | TransitionTarget::DynamicWorkflow { .. }
        )
    }) {
        vec![Requirement::LiveCrossWorkflow]
    } else {
        Vec::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn declared_environment_and_backend_requirements() {
        let authored = serde_json::from_value(json!({"id":"demo", "requiredEnvironment":["TOKEN_NAME"], "nodes":[{"id":"n","kind":"agent","backend":"codex-agent"}]})).unwrap();
        let def = WorkflowDefinition::materialize(authored).unwrap();
        assert_eq!(required_environment(&def), &["TOKEN_NAME"]);
        assert_eq!(
            required_backends(&def),
            std::collections::BTreeSet::from(["codex-agent".into()])
        );
    }
    #[test]
    fn cross_workflow_requirement_depends_on_capability() {
        let authored = serde_json::from_value(json!({"id":"demo","nodes":[{"id":"n","kind":"agent"}],"transitions":[{"fromStepId":"n","target":{"kind":"crossWorkflow","workflowId":"other"}}]})).unwrap();
        let def = WorkflowDefinition::materialize(authored).unwrap();
        assert_eq!(
            unsupported_features(&def, false),
            vec![Requirement::LiveCrossWorkflow]
        );
        assert!(unsupported_features(&def, true).is_empty());
    }
    #[test]
    fn external_fanout_is_not_live_cross_workflow() {
        let authored = serde_json::from_value(json!({"id":"demo","nodes":[{"id":"n","kind":"agent"}],"transitions":[{"fromStepId":"n","target":{"kind":"fanout","targetStepId":"entry","joinStepId":"n","externalWorkflowId":"other","fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]})).unwrap();
        let def = WorkflowDefinition::materialize(authored).unwrap();
        assert!(unsupported_features(&def, false).is_empty());
        assert!(unsupported_features(&def, true).is_empty());

        let authored = serde_json::from_value(json!({"id":"demo","nodes":[{"id":"n","kind":"agent"}],"transitions":[{"fromStepId":"n","target":{"kind":"crossWorkflow","workflowId":"other"}}]})).unwrap();
        let def = WorkflowDefinition::materialize(authored).unwrap();
        assert_eq!(
            unsupported_features(&def, false),
            vec![Requirement::LiveCrossWorkflow]
        );
    }
    #[test]
    fn environment_names_include_selected_registry_and_payload_sources() {
        let authored = serde_json::from_value(json!({"id":"w", "requiredEnvironment":["BASE"], "nodeRegistry":[{"id":"n", "nodeFile":"n.json", "requiredEnvironment":["REGISTRY"]}]})).unwrap();
        let definition = WorkflowDefinition::materialize(authored).unwrap();
        let id = crate::model::NodeId::new("n").unwrap();
        let payloads = crate::validate::NodePayloads::from([(
            id.clone(),
            json!({"requiredEnvironment":["BASE"], "agentEnvironment":{"TOKEN":{"fromEnv":"SECRET", "required":true}}, "apiKeyEnvironment":"API_KEY"}),
        )]);
        assert_eq!(
            environment_names(&definition, &payloads, None).unwrap(),
            ["API_KEY", "BASE", "REGISTRY", "SECRET"]
        );
        assert_eq!(
            environment_names(
                &definition,
                &payloads,
                Some(&std::collections::BTreeSet::new())
            )
            .unwrap(),
            ["BASE"]
        );
        let bad =
            crate::validate::NodePayloads::from([(id, json!({"apiKeyEnvironment":"BAD-NAME"}))]);
        assert!(environment_names(&definition, &bad, None).is_err());
    }
}
