//! Pure authored workflow inheritance resolution.

pub mod riela;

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

pub(crate) fn merge_monitor(
    parent: Option<crate::model::MonitorInstanceOverride>,
    child: Option<crate::model::MonitorInstanceOverride>,
) -> Option<crate::model::MonitorInstanceOverride> {
    let Some(child) = child else {
        return parent;
    };
    let mut result = parent.unwrap_or_default();
    if child.enabled.is_some() {
        result.enabled = child.enabled;
    }
    if child.interval_seconds.is_some() {
        result.interval_seconds = child.interval_seconds;
    }
    if child.max_instance_restarts.is_some() {
        result.max_instance_restarts = child.max_instance_restarts;
    }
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
    parent.defaults.autonomous_task = crate::model::resolve_autonomous_task(
        Some(&parent.defaults.autonomous_task),
        Some(&child.defaults.autonomous_task),
        None,
    );
    if let Some(child_pool) = child.defaults.autonomous_pool {
        let mut pool = parent.defaults.autonomous_pool.unwrap_or_default();
        macro_rules! overlay { ($($field:ident),+ $(,)?) => { $(if child_pool.$field.is_some() { pool.$field = child_pool.$field; })+ }; }
        overlay!(
            enabled,
            profile,
            max_slots,
            global_token_budget,
            max_cycles,
            retire_after_tasks,
            pending_review_sla_minutes,
            discovery_cadence_minutes,
            role_routing
        );
        if let Some(gate) = child_pool.review_gate {
            let mut merged = pool.review_gate.unwrap_or_default();
            if gate.enabled.is_some() {
                merged.enabled = gate.enabled;
            }
            pool.review_gate = Some(merged);
        }
        parent.defaults.autonomous_pool = Some(pool);
    }
    parent.defaults.stall_recovery = merge_stall(
        parent.defaults.stall_recovery,
        child.defaults.stall_recovery,
    );
    if child.defaults.monitor_instance.is_some() {
        parent.defaults.monitor_instance = child.defaults.monitor_instance;
    }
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
    fn autonomous_inheritance_table() {
        for (parent_defaults, child_defaults, expected_pool, attempts, failures, zones) in [
            (
                json!({"autonomousPool":{"enabled":true,"maxSlots":8},"maxAttempts":5,"maxMergeFailures":4,"conflictZones":["parent"]}),
                json!({}),
                json!({"enabled":true,"maxSlots":8}),
                5,
                4,
                "parent",
            ),
            (
                json!({"autonomousPool":{"enabled":true,"maxSlots":8},"maxAttempts":5,"maxMergeFailures":4,"conflictZones":["parent"]}),
                json!({"autonomousPool":{"enabled":false,"maxSlots":2},"maxAttempts":3,"maxMergeFailures":2,"conflictZones":["child"]}),
                json!({"enabled":false,"maxSlots":2}),
                3,
                2,
                "child",
            ),
            (
                json!({"autonomousPool":{"enabled":true,"maxSlots":8,"reviewGate":{"enabled":true}},"maxAttempts":5,"maxMergeFailures":4,"conflictZones":["parent"]}),
                json!({"autonomousPool":{"maxSlots":3,"reviewGate":{}},"maxAttempts":2}),
                json!({"enabled":true,"maxSlots":3,"reviewGate":{"enabled":true}}),
                2,
                4,
                "parent",
            ),
        ] {
            let parent: AuthoredWorkflow =
                serde_json::from_value(json!({"id":"base","defaults":parent_defaults})).unwrap();
            let child: AuthoredWorkflow = serde_json::from_value(
                json!({"id":"child","extends":"base","defaults":child_defaults}),
            )
            .unwrap();
            let entries = BTreeMap::from([
                (parent.id.clone(), parent),
                (child.id.clone(), child.clone()),
            ]);
            let result = resolve_extends(&child.id, &entries).unwrap();
            assert_eq!(
                serde_json::to_value(result.defaults.autonomous_pool.unwrap()).unwrap(),
                expected_pool
            );
            let task = result.defaults.autonomous_task;
            assert_eq!(task.max_attempts, Some(attempts));
            assert_eq!(task.max_merge_failures, Some(failures));
            assert_eq!(task.conflict_zones, Some(vec![zones.to_owned()]));
        }
    }
    #[test]
    fn monitor_step_overrides_node_and_workflow_defaults() {
        let workflow: AuthoredWorkflow = serde_json::from_value(json!({
            "id":"fixture",
            "defaults":{"monitorInstance":{"intervalSeconds":90}},
            "nodes":[{"id":"node","kind":"projection","monitorInstance":{"intervalSeconds":30}}],
            "steps":[{"id":"step","nodeId":"node","monitorInstance":{"intervalSeconds":5}}]
        }))
        .unwrap();
        let defaults = workflow.defaults.monitor_instance.as_ref();
        let node = workflow.nodes[0].monitor_instance.as_ref();
        let step = workflow.steps.as_ref().unwrap()[0]
            .monitor_instance
            .as_ref();
        assert_eq!(
            crate::model::resolve_monitor_instance(defaults, None, None).interval_seconds,
            90
        );
        assert_eq!(
            crate::model::resolve_monitor_instance(defaults, node, None).interval_seconds,
            30
        );
        assert_eq!(
            crate::model::resolve_monitor_instance(defaults, node, step).interval_seconds,
            5
        );
    }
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
