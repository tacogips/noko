//! Riela `1ef4e014` `enforceRequiredLoopPolicyPreflight`: only a `loop.required`
//! workflow is blocked, and only by its `loop.policies.process` declarations.

use noko_workflow::{
    agent_node,
    loop_model::Process,
    model::{NodeKind, NodeRole},
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Map, Value};

/// The diagnostic of the first denial, in step order.
pub(super) fn first_denial(
    workflow: &ValidatedWorkflow,
    payloads: &NodePayloads,
) -> Option<String> {
    let source = workflow.definition.authored();
    let metadata = source
        .loop_metadata
        .as_ref()
        .filter(|loop_| loop_.required)?;
    let process = &metadata.policies.process;
    workflow.steps.iter().find_map(|step| {
        let node = source
            .nodes
            .iter()
            .chain(&source.node_registry)
            .find(|node| node.id == step.step.node_id)?;
        let payload = payloads.get(&node.id).and_then(Value::as_object);
        // Riela evaluates only steps that have an agent, command, or container
        // payload; its add-on and other built-in nodes have none and are skipped.
        let (stdio, attributes) = match &node.kind {
            NodeKind::Agent(agent) => (None, Some(&agent.attributes)),
            NodeKind::Command(command) => (Some("command"), Some(&command.attributes)),
            NodeKind::Container(container) => (Some("container"), Some(&container.attributes)),
            NodeKind::Registry(reference) if reference.plugin.is_none() => (
                match payload?.get("nodeType").and_then(Value::as_str) {
                    Some("command") => Some("command"),
                    Some("container") => Some("container"),
                    _ => None,
                },
                None,
            ),
            NodeKind::Plugin(_)
            | NodeKind::Projection(_)
            | NodeKind::Sleep(_)
            | NodeKind::Registry(_) => return None,
        };
        let mut fields = payload.or(attributes).cloned().unwrap_or_default();
        agent_node::pin_backend(&mut fields, agent_node::default_backend(&source.defaults));
        denial(process, step, stdio, &fields)
    })
}

fn denial(
    process: &Process,
    step: &ValidatedStep,
    stdio: Option<&str>,
    fields: &Map<String, Value>,
) -> Option<String> {
    let id = &step.step.id;
    let blocked = |policy: &str, reason: String| format!("loop policy denied {policy}: {reason}");
    let text = |key: &str| fields.get(key).and_then(Value::as_str);
    if !process.allowed_backends.is_empty() {
        let backend = stdio
            .or_else(|| text("executionBackend"))
            .unwrap_or("unspecified");
        if !process
            .allowed_backends
            .iter()
            .any(|allowed| allowed == backend)
        {
            return Some(blocked(
                "process.allowedBackends",
                format!("step {id} uses backend {backend}"),
            ));
        }
    }
    if step.step.role == Some(NodeRole::Worker)
        && let Some(required) = process
            .required_worker_model
            .as_deref()
            .filter(|model| !model.is_empty())
    {
        let model = text("model").unwrap_or_default();
        if model != required {
            let model = if model.is_empty() { "<empty>" } else { model };
            return Some(blocked(
                "process.requiredWorkerModel",
                format!("step {id} model {model}, required {required}"),
            ));
        }
    }
    let command = command_line(fields)?;
    [
        ("process.nestedRiela", &process.nested_riela, "riela"),
        ("process.nestedCodex", &process.nested_codex, "codex"),
    ]
    .into_iter()
    .find(|(_, declared, executable)| {
        declared.as_deref() == Some("deny") && invokes(&command, executable)
    })
    .map(|(policy, ..)| {
        blocked(
            policy,
            format!("step {id} command invokes denied nested process"),
        )
    })
}

fn command_line(fields: &Map<String, Value>) -> Option<String> {
    let strings = |value: Option<&Value>| -> Vec<String> {
        value
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|part| part.as_str().map(str::to_owned))
            .collect()
    };
    if let Some(command) = fields.get("command").filter(|value| !value.is_null()) {
        let executable = command.get("executable").and_then(Value::as_str)?;
        let mut parts = vec![executable.to_owned()];
        parts.extend(strings(command.get("arguments")));
        return Some(parts.join(" "));
    }
    let container = fields.get("container").filter(|value| !value.is_null())?;
    Some(strings(container.get("command")).join(" "))
}

/// Riela's `(^|[\s;&|()])name($|[\s;&|()])`, case-insensitive.
fn invokes(command: &str, executable: &str) -> bool {
    command
        .split(|c: char| c.is_whitespace() || matches!(c, ';' | '&' | '|' | '(' | ')'))
        .any(|word| word.eq_ignore_ascii_case(executable))
}

#[cfg(test)]
mod tests;
