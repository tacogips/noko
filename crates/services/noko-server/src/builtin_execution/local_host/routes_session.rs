//! Which steps of a workflow reuse a vendor session, as Riela resolves it.
//!
//! A step's own `sessionPolicy` replaces its node's whole policy.

use noko_workflow::{
    model::{AuthoredWorkflow, NodeId, NodeKind, StepRef},
    validate::NodePayloads,
};
use serde_json::{Map, Value};

/// The authored payload of an agent node, as the routes are built from it.
fn node_payload(
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    node_id: &NodeId,
) -> Option<Map<String, Value>> {
    if let Some(Value::Object(payload)) = payloads.get(node_id) {
        return Some(payload.clone());
    }
    workflow
        .nodes
        .iter()
        .chain(&workflow.node_registry)
        .find(|node| &node.id == node_id)
        .and_then(|node| match &node.kind {
            NodeKind::Agent(agent) => Some(agent.attributes.clone()),
            _ => None,
        })
}

/// The `sessionPolicy` a dispatch of `step` follows.
fn effective_policy(
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    step: &StepRef,
) -> Option<Value> {
    step.attributes.get("sessionPolicy").cloned().or_else(|| {
        node_payload(workflow, payloads, &step.node_id)?
            .get("sessionPolicy")
            .cloned()
    })
}

/// Whether another step of the workflow reuses the session of `step_id`.
pub(super) fn is_consumed(
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    step_id: &str,
) -> bool {
    let reuses = |policy: Option<Value>| {
        policy.is_some_and(|policy| {
            policy.get("mode").and_then(Value::as_str) == Some("reuse")
                && policy
                    .get("inheritFromStepId")
                    .and_then(Value::as_str)
                    .is_some_and(|inherited| inherited.trim() == step_id)
        })
    };
    if workflow.steps.is_none() {
        // A shorthand workflow runs one implicit step per node, named by the
        // node id: its policy is the node's own.
        return workflow
            .nodes
            .iter()
            .chain(&workflow.node_registry)
            .any(|node| {
                reuses(
                    node_payload(workflow, payloads, &node.id)
                        .and_then(|payload| payload.get("sessionPolicy").cloned()),
                )
            });
    }
    workflow
        .steps
        .iter()
        .flatten()
        .any(|candidate| reuses(effective_policy(workflow, payloads, candidate)))
}

/// Gives the route payload of `step` the policy the runner resolves for it.
pub(super) fn apply_step_policy(payload: &mut Map<String, Value>, step: &StepRef) {
    if let Some(policy) = step.attributes.get("sessionPolicy") {
        payload.insert("sessionPolicy".into(), policy.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn workflow() -> AuthoredWorkflow {
        serde_json::from_value(json!({
            "id": "w",
            "nodes": [
                {"id":"n","kind":"agent","sessionPolicy":{"mode":"reuse","inheritFromStepId":"a"}},
                {"id":"m","kind":"agent"}
            ],
            "steps": [
                {"id":"a","nodeId":"m"},
                {"id":"b","nodeId":"n"},
                {"id":"c","nodeId":"n","sessionPolicy":{"mode":"new"}},
                {"id":"d","nodeId":"m","sessionPolicy":{"mode":"reuse","inheritFromStepId":" c "}}
            ]
        }))
        .unwrap()
    }

    #[test]
    fn a_step_policy_replaces_the_whole_node_policy_when_deciding_consumers() {
        let workflow = workflow();
        let payloads = NodePayloads::new();
        // `b` inherits `a` through its node; `c` overrides that with a new session.
        assert!(is_consumed(&workflow, &payloads, "a"));
        // `d` inherits `c`; Riela trims the id before it compares.
        assert!(is_consumed(&workflow, &payloads, "c"));
        assert!(!is_consumed(&workflow, &payloads, "b"));
        assert!(!is_consumed(&workflow, &payloads, "d"));
    }

    #[test]
    fn a_shorthand_workflow_without_steps_names_implicit_steps_by_node_id() {
        let workflow: AuthoredWorkflow = serde_json::from_value(json!({
            "id": "w",
            "nodes": [
                {"id":"first","kind":"agent"},
                {"id":"second","kind":"agent","sessionPolicy":{"mode":"reuse","inheritFromStepId":"first"}}
            ]
        }))
        .unwrap();
        assert!(workflow.steps.is_none());
        let payloads = NodePayloads::new();
        assert!(is_consumed(&workflow, &payloads, "first"));
        assert!(!is_consumed(&workflow, &payloads, "second"));
    }

    #[test]
    fn node_policy_comes_from_the_supplied_payload_first() {
        let workflow = workflow();
        let mut payloads = NodePayloads::new();
        payloads.insert(
            NodeId::new("n").unwrap(),
            json!({"executionBackend":"codex-agent","sessionPolicy":{"mode":"reuse","inheritFromStepId":"d"}}),
        );
        assert!(!is_consumed(&workflow, &payloads, "a"));
        assert!(is_consumed(&workflow, &payloads, "d"));
    }

    #[test]
    fn a_step_policy_overlays_the_route_payload() {
        let workflow = workflow();
        let step = workflow
            .steps
            .iter()
            .flatten()
            .find(|s| s.id.as_str() == "d");
        let mut payload = json!({"sessionPolicy":{"mode":"new"}})
            .as_object()
            .unwrap()
            .clone();
        apply_step_policy(&mut payload, step.unwrap());
        assert_eq!(payload["sessionPolicy"]["mode"], "reuse");
        let step = workflow
            .steps
            .iter()
            .flatten()
            .find(|s| s.id.as_str() == "a");
        let mut payload = json!({"sessionPolicy":{"mode":"reuse"}})
            .as_object()
            .unwrap()
            .clone();
        apply_step_policy(&mut payload, step.unwrap());
        assert_eq!(payload["sessionPolicy"]["mode"], "reuse");
    }
}
