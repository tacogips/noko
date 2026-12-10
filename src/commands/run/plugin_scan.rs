//! Discover plugin requirements throughout the reachable workflow graph.
use noko_workflow::{
    model::{AuthoredWorkflow, NodeKind, TransitionTarget},
    validate::NodePayloads,
};
use std::collections::HashSet;

type Bundle = (AuthoredWorkflow, NodePayloads);

pub(super) fn has_plugins(
    root: Bundle,
    mut load: impl FnMut(&str) -> Result<Bundle, String>,
) -> Result<bool, String> {
    let mut visited = HashSet::new();
    let mut pending = vec![root];
    while let Some((workflow, payloads)) = pending.pop() {
        if !visited.insert(workflow.id.as_str().to_owned()) {
            continue;
        }
        if workflow
            .nodes
            .iter()
            .chain(&workflow.node_registry)
            .any(|node| match &node.kind {
                NodeKind::Plugin(_) => true,
                NodeKind::Registry(registry) => {
                    registry.plugin.is_some()
                        || payloads
                            .get(&node.id)
                            .and_then(|value| value.get("nodeType"))
                            .and_then(|value| value.as_str())
                            == Some("plugin")
                }
                _ => false,
            })
        {
            return Ok(true);
        }
        let mut targets = Vec::new();
        for transition in &workflow.transitions {
            match &transition.target {
                TransitionTarget::CrossWorkflow { workflow_id, .. } => {
                    targets.push(workflow_id.as_str())
                }
                TransitionTarget::Fanout {
                    external_workflow_id: Some(id),
                    ..
                } => targets.push(id.as_str()),
                TransitionTarget::DynamicWorkflow { .. } => {
                    return Ok(true);
                }
                _ => {}
            }
        }
        for step in workflow.steps.iter().flatten() {
            for transition in &step.transitions {
                if transition.dynamic_workflow.is_some() {
                    return Ok(true);
                }
                if let Some(id) = &transition.to_workflow_id {
                    targets.push(id.as_str());
                }
            }
        }
        for target in targets {
            if !visited.contains(target) {
                pending.push(load(target)?);
            }
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn bundle(value: serde_json::Value) -> Bundle {
        (serde_json::from_value(value).unwrap(), NodePayloads::new())
    }
    #[test]
    fn detects_plugins_in_nested_called_workflows_and_terminates_cycles() {
        let root = bundle(
            json!({"id":"root","steps":[{"id":"s","nodeId":"n","transitions":[{"toStepId":"s","toWorkflowId":"child"}]}]}),
        );
        let child = || {
            bundle(
                json!({"id":"child","steps":[{"id":"s","nodeId":"n","transitions":[{"toStepId":"s","toWorkflowId":"root"},{"toStepId":"s","toWorkflowId":"leaf"}]}]}),
            )
        };
        let leaf = || {
            bundle(json!({"id":"leaf","nodes":[{"id":"p","kind":"plugin","pluginId":"foo/bar"}]}))
        };
        assert!(
            has_plugins(root, |id| match id {
                "child" => Ok(child()),
                "leaf" => Ok(leaf()),
                _ => Err(id.into()),
            })
            .unwrap()
        );
    }
}
