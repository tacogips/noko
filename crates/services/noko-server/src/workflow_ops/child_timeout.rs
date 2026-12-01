//! Reject generated-child timeout settings that could override host supervision.

use noko_session::AdapterError;
use noko_workflow::{model::WorkflowDefinition, validate::NodePayloads};

pub(super) fn reject_authored_timeouts(
    definition: &WorkflowDefinition,
    payloads: &NodePayloads,
) -> Result<(), AdapterError> {
    let authored = definition.authored();
    let has_timeout = authored.defaults.attributes.contains_key("timeoutMs")
        || definition
            .steps()
            .iter()
            .any(|step| step.attributes.contains_key("timeoutMs"))
        || authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .map(serde_json::to_value)
            .any(|node| node.map_or(true, |node| node.get("timeoutMs").is_some()))
        || payloads
            .values()
            .any(|payload| payload.get("timeoutMs").is_some());
    if has_timeout {
        return Err(AdapterError("nested workflow execution failed".into()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::model::{AuthoredWorkflow, NodeId};
    use serde_json::{Value, json};

    fn definition(value: Value) -> WorkflowDefinition {
        let authored: AuthoredWorkflow = serde_json::from_value(value).unwrap();
        WorkflowDefinition::materialize(authored).unwrap()
    }

    #[test]
    fn rejects_each_timeout_source_even_if_null() {
        let base = json!({"id":"child", "nodes":[{"id":"n", "kind":"agent"}],
            "steps":[{"id":"s", "nodeId":"n"}]});
        for path in ["step", "node", "registry", "default", "payload"] {
            let mut source = base.clone();
            let mut payloads = NodePayloads::new();
            match path {
                "step" => source["steps"][0]["timeoutMs"] = Value::Null,
                "node" => source["nodes"][0]["timeoutMs"] = json!(5),
                "registry" => {
                    source["nodeRegistry"] =
                        json!([{ "id":"other", "kind":"agent", "timeoutMs":5 }])
                }
                "default" => source["defaults"] = json!({"timeoutMs":5}),
                "payload" => {
                    payloads.insert(NodeId::new("n").unwrap(), json!({"timeoutMs":5}));
                }
                _ => unreachable!(),
            }
            assert!(
                reject_authored_timeouts(&definition(source), &payloads).is_err(),
                "{path}"
            );
        }
        assert!(reject_authored_timeouts(&definition(base), &NodePayloads::new()).is_ok());
    }
}
