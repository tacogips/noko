//! Riela's output schema requirement for agent nodes that drive conditional labels.

use super::{
    NodePayloads, ValidationIssue, find_node, issue, node_validation::node_attributes,
    schema_sources,
};
use crate::model::{NodeKind, WorkflowDefinition};

/// Agent nodes behind a label other than `always` must declare an output schema.
///
/// Mirrors Riela `WorkflowValidation.swift`: `true` also counts as conditional.
/// Callers without a resolved bundle may pass partial payloads.
#[must_use]
pub fn conditional_schema_issues(
    definition: &WorkflowDefinition,
    payloads: &NodePayloads,
) -> Vec<ValidationIssue> {
    let source = definition.authored();
    let default_backend = crate::agent_node::default_backend(&source.defaults);
    let mut issues = Vec::new();
    for step in definition.steps() {
        let conditional = definition.transitions().iter().any(|transition| {
            transition.from_step_id == step.id
                && transition
                    .target
                    .label()
                    .is_some_and(|label| label.as_str() != "always")
        });
        if !conditional {
            continue;
        }
        let Some(node) = find_node(source, &step.node_id) else {
            continue;
        };
        let payload = payloads.get(&node.id);
        // An unresolved node file may declare the schema; its load error is
        // reported elsewhere.
        if payload.is_none() && node_attributes(&node.kind).contains_key("nodeFile") {
            continue;
        }
        let agent = matches!(node.kind, NodeKind::Agent(_))
            || payload.is_some_and(|payload| {
                crate::agent_node::payload_node_type(payload, default_backend) == Some("agent")
            });
        if !agent {
            continue;
        }
        let (schema, from) = schema_sources(&node.kind, payload);
        if schema.is_none() && from.is_none() {
            issues.push(issue(
                &format!("/payloads/{}/output/jsonSchema", node.id),
                "missingSchema",
                "agent node driving a conditional label must declare an output schema",
            ));
        }
    }
    issues
}
