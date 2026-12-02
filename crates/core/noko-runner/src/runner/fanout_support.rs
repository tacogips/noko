//! Shared admission and runtime checks for local fanout publication.

use noko_workflow::fanout::FanoutDeclaration;

pub(crate) fn unsupported_local_fanout(
    decl: &FanoutDeclaration,
    read_only: bool,
) -> Option<&'static str> {
    if decl.write_ownership.is_some() {
        Some("write_ownership")
    } else if decl.change_tracking.is_some() {
        Some("change_tracking")
    } else if decl.concurrency.is_some_and(|limit| limit > 1) && !read_only {
        Some("concurrency_requires_read_only")
    } else {
        None
    }
}

/// Conservatively verify every reachable node before the join against effective metadata.
pub(crate) fn read_only_chain(
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    entry: &noko_workflow::model::StepId,
    join: Option<&noko_workflow::model::StepId>,
) -> bool {
    use noko_workflow::model::{NodeKind, TransitionTarget};
    let authored = workflow.definition.authored();
    let mut pending = vec![entry.clone()];
    let mut seen = std::collections::BTreeSet::new();
    while let Some(id) = pending.pop() {
        if Some(&id) == join || !seen.insert(id.clone()) {
            continue;
        }
        let Some(step) = workflow.steps.iter().find(|step| step.step.id == id) else {
            return false;
        };
        let Some(node) = authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .find(|node| node.id == step.step.node_id)
        else {
            return false;
        };
        let NodeKind::Agent(agent) = &node.kind else {
            return false;
        };
        let effective = |key: &str| {
            step.step
                .attributes
                .get(key)
                .or_else(|| payloads.get(&node.id).and_then(|value| value.get(key)))
                .or_else(|| agent.attributes.get(key))
                .or_else(|| authored.defaults.attributes.get(key))
        };
        if effective("agentSandbox").and_then(serde_json::Value::as_str) != Some("read-only") {
            return false;
        }
        // Unknown tool arguments or backend defaults can grant write access even
        // when the agent sandbox declaration itself is read-only.
        let Some(policy) = effective("agentToolPolicy").and_then(|value| {
            serde_json::from_value::<noko_workflow::model::AgentToolPolicy>(value.clone()).ok()
        }) else {
            return false;
        };
        if policy.preset != Some(noko_workflow::model::ToolPreset::None)
            || policy.mode == Some(noko_workflow::model::ToolMode::BackendDefault)
            || !policy.additional_arguments.is_empty()
            || !policy.codex_arguments.is_empty()
            || !policy.claude_arguments.is_empty()
            || !policy.cursor_arguments.is_empty()
        {
            return false;
        }
        if let Some(value) = effective("sandbox") {
            let Ok(sandbox) =
                serde_json::from_value::<noko_workflow::instance::sandbox::Sandbox>(value.clone())
            else {
                return false;
            };
            if !sandbox.write_paths.is_empty()
                || sandbox
                    .container
                    .as_ref()
                    .is_some_and(|container| container.mounts.iter().any(|mount| !mount.read_only))
            {
                return false;
            }
        }
        let mut outgoing = false;
        for transition in workflow
            .definition
            .transitions()
            .iter()
            .filter(|edge| edge.from_step_id == id)
        {
            outgoing = true;
            match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => pending.push(to_step_id.clone()),
                _ => return false,
            }
        }
        if !outgoing && join.is_some() {
            return false;
        }
    }
    true
}
