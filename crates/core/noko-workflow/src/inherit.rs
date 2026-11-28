//! Pure authored workflow inheritance resolution.

use crate::model::{AuthoredWorkflow, StallRecoveryPolicy, WorkflowId};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use thiserror::Error;

/// An inheritance graph or layer is invalid.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum InheritanceError {
    #[error("workflow not found: {0}")]
    Missing(WorkflowId),
    #[error("workflow inheritance cycle at {0}")]
    Cycle(WorkflowId),
    #[error("workflow entry does not match key {0}")]
    MismatchedId(WorkflowId),
    #[error("duplicate {kind} id in workflow {workflow}: {id}")]
    Duplicate {
        workflow: WorkflowId,
        kind: &'static str,
        id: String,
    },
}

fn merge_map(parent: &mut Map<String, Value>, child: Map<String, Value>) {
    for (key, value) in child {
        if let (Some(Value::Object(existing)), Value::Object(new)) = (parent.get_mut(&key), &value)
        {
            merge_map(existing, new.clone());
        } else {
            parent.insert(key, value);
        }
    }
}

pub(crate) fn merge_stall(
    parent: Option<StallRecoveryPolicy>,
    child: Option<StallRecoveryPolicy>,
) -> Option<StallRecoveryPolicy> {
    let Some(child) = child else {
        return parent;
    };
    let mut result = parent.unwrap_or_default();
    macro_rules! overlay { ($($field:ident),+ $(,)?) => { $(if child.$field.is_some() { result.$field = child.$field; })+ }; }
    overlay!(
        enabled,
        check_interval_seconds,
        stall_threshold_seconds,
        nudge_grace_seconds,
        strategy,
        nudge_prompt,
        max_nudges,
        max_handover_restarts,
        handover_prompt_template
    );
    Some(result)
}

fn validate_unique(workflow: &AuthoredWorkflow) -> Result<(), InheritanceError> {
    let mut nodes = BTreeSet::new();
    for node in &workflow.nodes {
        if !nodes.insert(&node.id) {
            return Err(InheritanceError::Duplicate {
                workflow: workflow.id.clone(),
                kind: "node",
                id: node.id.to_string(),
            });
        }
    }
    let mut registry = BTreeSet::new();
    for node in &workflow.node_registry {
        if !registry.insert(&node.id) {
            return Err(InheritanceError::Duplicate {
                workflow: workflow.id.clone(),
                kind: "registry node",
                id: node.id.to_string(),
            });
        }
    }
    let mut steps = BTreeSet::new();
    if let Some(items) = &workflow.steps {
        for step in items {
            if !steps.insert(&step.id) {
                return Err(InheritanceError::Duplicate {
                    workflow: workflow.id.clone(),
                    kind: "step",
                    id: step.id.to_string(),
                });
            }
        }
    }
    Ok(())
}

fn merge(mut parent: AuthoredWorkflow, child: AuthoredWorkflow) -> AuthoredWorkflow {
    parent.id = child.id;
    if child.description.is_some() {
        parent.description = child.description;
    }
    for name in child.required_environment {
        if !parent.required_environment.contains(&name) {
            parent.required_environment.push(name);
        }
    }
    parent.extends = None;
    parent.defaults.stall_recovery = merge_stall(
        parent.defaults.stall_recovery,
        child.defaults.stall_recovery,
    );
    merge_map(&mut parent.defaults.attributes, child.defaults.attributes);
    merge_map(&mut parent.attributes, child.attributes);
    for node in child.nodes {
        if let Some(old) = parent.nodes.iter_mut().find(|old| old.id == node.id) {
            *old = node;
        } else {
            parent.nodes.push(node);
        }
    }
    for node in child.node_registry {
        if let Some(old) = parent
            .node_registry
            .iter_mut()
            .find(|old| old.id == node.id)
        {
            *old = node;
        } else {
            parent.node_registry.push(node);
        }
    }
    for memory in child.memories {
        if let Some(old) = parent.memories.iter_mut().find(|old| old.id == memory.id) {
            *old = memory;
        } else {
            parent.memories.push(memory);
        }
    }
    if child.loop_metadata.is_some() {
        parent.loop_metadata = child.loop_metadata;
    }
    if child.handover.is_some() {
        parent.handover = child.handover;
    }
    merge_map(
        &mut parent.trigger_defaults.settings,
        child.trigger_defaults.settings,
    );
    if child.admission.is_some() {
        parent.admission = child.admission;
    }
    if let Some(child_steps) = child.steps {
        let target = parent.steps.get_or_insert_with(Vec::new);
        for step in child_steps {
            if let Some(old) = target.iter_mut().find(|old| old.id == step.id) {
                *old = step;
            } else {
                target.push(step);
            }
        }
    }
    parent.transitions.extend(child.transitions);
    parent
}

/// Resolve a workflow and its parents from caller-supplied authored definitions.
pub fn resolve_extends(
    id: &WorkflowId,
    workflows: &BTreeMap<WorkflowId, AuthoredWorkflow>,
) -> Result<AuthoredWorkflow, InheritanceError> {
    let mut seen = BTreeSet::new();
    let mut chain = Vec::new();
    let mut current = id.clone();
    loop {
        if !seen.insert(current.clone()) {
            return Err(InheritanceError::Cycle(current));
        }
        let workflow = workflows
            .get(&current)
            .ok_or_else(|| InheritanceError::Missing(current.clone()))?;
        if workflow.id != current {
            return Err(InheritanceError::MismatchedId(current));
        }
        validate_unique(workflow)?;
        chain.push(workflow.clone());
        let Some(parent) = &workflow.extends else {
            break;
        };
        current = parent.clone();
    }
    let mut result = chain
        .pop()
        .ok_or_else(|| InheritanceError::Missing(id.clone()))?;
    while let Some(child) = chain.pop() {
        result = merge(result, child);
    }
    result.extends = None;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn cycle_rejection_and_deterministic_merge() {
        let parent: AuthoredWorkflow = serde_json::from_value(json!({"id":"base", "defaults":{"stallRecovery":{"checkIntervalSeconds":60,"stallThresholdSeconds":180}}, "nodes":[{"id":"a","kind":"agent"}]})).unwrap();
        let child: AuthoredWorkflow = serde_json::from_value(json!({"id":"child", "extends":"base", "defaults":{"stallRecovery":{"stallThresholdSeconds":300}}, "nodes":[{"id":"b","kind":"agent"}]})).unwrap();
        let entries = BTreeMap::from([
            (parent.id.clone(), parent.clone()),
            (child.id.clone(), child.clone()),
        ]);
        let result = resolve_extends(&child.id, &entries).unwrap();
        let stall = result.defaults.stall_recovery.unwrap();
        assert_eq!(
            (stall.check_interval_seconds, stall.stall_threshold_seconds),
            (Some(60), Some(300))
        );
        assert_eq!(
            result
                .nodes
                .iter()
                .map(|n| n.id.as_str())
                .collect::<Vec<_>>(),
            vec!["a", "b"]
        );
        let mut cycle = parent;
        cycle.extends = Some(child.id.clone());
        let entries =
            BTreeMap::from([(cycle.id.clone(), cycle), (child.id.clone(), child.clone())]);
        assert!(matches!(
            resolve_extends(&child.id, &entries),
            Err(InheritanceError::Cycle(_))
        ));
    }
}
