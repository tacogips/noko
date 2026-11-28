//! Agent output schema requirements induced by plugin templates.

use super::{NodePayloads, ValidationIssue, find_node, issue, schema_sources};
use crate::model::{NodeKind, StepId, TransitionTarget, WorkflowDefinition};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

pub(super) fn validate_template_dependencies(
    definition: &WorkflowDefinition,
    payloads: &NodePayloads,
    issues: &mut Vec<ValidationIssue>,
) {
    let source = definition.authored();
    let mut incoming: BTreeMap<&StepId, Vec<&StepId>> = BTreeMap::new();
    for transition in definition.transitions() {
        if let TransitionTarget::Local { to_step_id, .. } = &transition.target {
            incoming
                .entry(to_step_id)
                .or_default()
                .push(&transition.from_step_id);
        }
    }
    for consumer in definition.steps() {
        let Some(node) = find_node(source, &consumer.node_id) else {
            continue;
        };
        let plugin = match &node.kind {
            NodeKind::Plugin(plugin) => plugin,
            NodeKind::Registry(registry) => match &registry.plugin {
                Some(plugin) => plugin,
                None => continue,
            },
            _ => continue,
        };
        let input_keys: BTreeSet<String> = plugin
            .attributes
            .get("inputs")
            .and_then(Value::as_object)
            .map(|map| map.keys().cloned().collect())
            .unwrap_or_default();
        let mut fields = BTreeSet::new();
        for (key, keys) in [("config", Some(&input_keys)), ("inputs", None)] {
            if let Some(value) = plugin.attributes.get(key) {
                for path in crate::retry::template_reference_paths(value) {
                    if let Some(field) = crate::retry::payload_field(&path, keys) {
                        fields.insert(field);
                    }
                }
            }
        }
        if fields.is_empty() {
            continue;
        }
        let mut visited = BTreeSet::new();
        let mut pending = incoming.get(&consumer.id).cloned().unwrap_or_default();
        while let Some(id) = pending.pop() {
            if !visited.insert(id) {
                continue;
            }
            let Some(step) = definition.steps().iter().find(|step| &step.id == id) else {
                continue;
            };
            let Some(producer) = find_node(source, &step.node_id) else {
                continue;
            };
            let payload = payloads.get(&producer.id);
            let agent = matches!(producer.kind, NodeKind::Agent(_))
                || payload.is_some_and(|payload| {
                    payload.get("nodeType").and_then(Value::as_str) == Some("agent")
                        || payload.get("executionBackend").is_some()
                });
            if agent {
                let (schema, from) = schema_sources(&producer.kind, payload);
                if schema.is_none() && from.is_none() {
                    issues.push(issue(
                        &format!("/payloads/{}/output/jsonSchema", producer.id),
                        "missingSchema",
                        "agent output referenced by a plugin template must declare a schema",
                    ));
                } else if let Some(schema) = schema {
                    let properties = schema.get("properties").and_then(Value::as_object);
                    for field in &fields {
                        if !properties.is_some_and(|properties| properties.contains_key(field)) {
                            issues.push(issue(
                                &format!(
                                    "/payloads/{}/output/jsonSchema/properties/{field}",
                                    producer.id
                                ),
                                "missingProperty",
                                "template payload field is absent from the agent output schema",
                            ));
                        }
                    }
                }
                continue;
            }
            if payload.is_some() {
                continue;
            }
            let plugin = match &producer.kind {
                NodeKind::Plugin(plugin) => plugin,
                NodeKind::Registry(registry) => match &registry.plugin {
                    Some(plugin) => plugin,
                    None => continue,
                },
                _ => continue,
            };
            if matches!(
                plugin.plugin_id.as_str(),
                "noko/git-commit" | "noko/git-push" | "noko/git-publish-branch"
            ) {
                continue;
            }
            if let Some(previous) = incoming.get(&step.id) {
                pending.extend(previous.iter().copied());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn producer_walk_requires_fields_and_stops_at_finalization() {
        let make = |middle: Option<&str>| {
            let mut nodes = vec![
                json!({"id":"a", "kind":"agent"}),
                json!({"id":"c", "kind":"plugin", "pluginId":"noko/consume", "inputs":{"token":"{{ input.token }}"}}),
            ];
            let mut transitions = Vec::new();
            if let Some(plugin) = middle {
                nodes.push(json!({"id":"m", "kind":"plugin", "pluginId":plugin}));
                transitions
                    .push(json!({"fromStepId":"a", "target":{"kind":"local", "toStepId":"m"}}));
                transitions
                    .push(json!({"fromStepId":"m", "target":{"kind":"local", "toStepId":"c"}}));
            } else {
                transitions
                    .push(json!({"fromStepId":"a", "target":{"kind":"local", "toStepId":"c"}}));
            }
            let source = serde_json::from_value(
                json!({"id":"demo", "nodes":nodes, "transitions":transitions}),
            )
            .unwrap();
            WorkflowDefinition::materialize(source).unwrap()
        };
        let payloads = NodePayloads::from([(
            crate::model::NodeId::new("a").unwrap(),
            json!({"output":{"jsonSchema":{"type":"object"}}}),
        )]);
        let mut issues = Vec::new();
        validate_template_dependencies(&make(None), &NodePayloads::new(), &mut issues);
        assert!(issues.iter().any(|issue| issue.code == "missingSchema"));
        issues.clear();
        validate_template_dependencies(&make(None), &payloads, &mut issues);
        assert!(issues.iter().any(|issue| issue.code == "missingProperty"));
        issues.clear();
        validate_template_dependencies(&make(Some("noko/git-commit")), &payloads, &mut issues);
        assert!(issues.is_empty());
        let payloads = NodePayloads::from([(
            crate::model::NodeId::new("a").unwrap(),
            json!({"output":{"jsonSchema":{"properties":{"token":{"type":"string"}}}}}),
        )]);
        validate_template_dependencies(&make(None), &payloads, &mut issues);
        assert!(issues.is_empty());
    }
    #[test]
    fn producer_authored_schema_is_checked_without_payload() {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"a", "kind":"agent", "jsonSchema":{"properties":{"token":{"type":"string"}}}}, {"id":"c", "kind":"plugin", "pluginId":"noko/consume", "inputs":{"token":"{{ input.token }}"}}], "transitions":[{"fromStepId":"a", "target":{"kind":"local", "toStepId":"c"}}]})).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let mut issues = Vec::new();
        validate_template_dependencies(&definition, &NodePayloads::new(), &mut issues);
        assert!(issues.is_empty());
    }
    #[test]
    fn default_validator_checks_agent_producer_without_payload() {
        use super::super::DefaultValidator;
        use crate::plugin::{PluginCatalog, ValidationContext};
        let catalog = PluginCatalog {
            allowed: BTreeSet::from([crate::model::PluginId::new("noko/consume").unwrap()]),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let make = |agent| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[agent, {"id":"c", "kind":"plugin", "pluginId":"noko/consume", "inputs":{"token":"{{ input.token }}"}}], "transitions":[{"fromStepId":"a", "target":{"kind":"local", "toStepId":"c"}}]})).unwrap();
            WorkflowDefinition::materialize(source).unwrap()
        };
        let issues = DefaultValidator
            .validate(make(json!({"id":"a", "kind":"agent"})), &context)
            .unwrap_err();
        assert!(issues.iter().any(|issue| issue.code == "missingSchema"));
        assert!(DefaultValidator.validate(make(json!({"id":"a", "kind":"agent", "jsonSchema":{"type":"object", "properties":{"token":{"type":"string"}}}})), &context).is_ok());
    }
}
