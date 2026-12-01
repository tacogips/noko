//! Select a private-workflow node only from the exact pinned launch definition.
use noko_registry::definition::document::Document;
use noko_session::{AdapterError, PluginAuthoredContext};
use noko_workflow::{
    instance::sandbox::Sandbox,
    model::{NodeKind, StepId, WorkflowDefinition, WorkflowId},
};
use serde_json::Value;
use std::collections::BTreeMap;

pub(super) struct BoundNode {
    pub sandbox: Sandbox,
    pub environment: BTreeMap<String, String>,
    pub config: Value,
    pub version: Option<String>,
}

fn denied() -> AdapterError {
    AdapterError("workflow operation unauthorized".into())
}

/// The caller must first authenticate the persisted owner, source pin and running attempt.
/// Instance-specific or payload-patched routes are denied until their effective values
/// can be bound to the independently persisted admission.
pub(super) fn select(
    document: &Document,
    metadata: &Value,
    workflow: &WorkflowId,
    step_id: &StepId,
    authored: PluginAuthoredContext<'_>,
) -> Result<BoundNode, AdapterError> {
    let witness = metadata.get("_nokoRecoveryWitness").ok_or_else(denied)?;
    if witness.get("instance") != Some(&Value::Null)
        || witness.get("definition")
            != serde_json::to_value(&document.runtime.workflow)
                .ok()
                .as_ref()
        || witness.get("payloads")
            != serde_json::to_value(&document.runtime.node_payloads)
                .ok()
                .as_ref()
        || &document.runtime.workflow.id != workflow
    {
        return Err(denied());
    }
    let graph =
        WorkflowDefinition::materialize(document.runtime.workflow.clone()).map_err(|_| denied())?;
    let step = graph
        .steps()
        .iter()
        .find(|step| &step.id == step_id)
        .ok_or_else(denied)?;
    if document.runtime.node_payloads.contains_key(&step.node_id) {
        return Err(denied());
    }
    let node = graph
        .authored()
        .nodes
        .iter()
        .chain(&graph.authored().node_registry)
        .find(|node| node.id == step.node_id)
        .ok_or_else(denied)?;
    let NodeKind::Plugin(plugin) = &node.kind else {
        return Err(denied());
    };
    if plugin.plugin_id.as_str() != "noko/private-workflow"
        || plugin.attributes.contains_key("container")
    {
        return Err(denied());
    }
    let version = plugin
        .attributes
        .get("version")
        .map(|v| v.as_str().ok_or_else(denied))
        .transpose()?;
    let config = plugin
        .attributes
        .get("config")
        .and_then(Value::as_object)
        .ok_or_else(denied)?;
    if version != authored.version || Some(config) != authored.config {
        return Err(denied());
    }
    let sandbox = serde_json::from_value(
        plugin
            .attributes
            .get("sandbox")
            .cloned()
            .ok_or_else(denied)?,
    )
    .map_err(|_| denied())?;
    let environment = plugin
        .attributes
        .get("env")
        .map(|value| serde_json::from_value(value.clone()).map_err(|_| denied()))
        .transpose()?
        .unwrap_or_default();
    Ok(BoundNode {
        sandbox,
        environment,
        config: Value::Object(config.clone()),
        version: version.map(str::to_owned),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn rejects_unbound_effective_node_and_route() {
        let document: Document = serde_json::from_value(json!({
            "formatVersion": 1,
            "runtime": {"workflow": {"id":"parent", "nodes":[{
                "id":"node", "kind":"plugin", "pluginId":"noko/private-workflow",
                "version":"1", "config":{"workflowId":"child"},
                "sandbox":{"backend":"container", "ephemeralHome":true},
                "env":{"SAFE":"value"}
            }], "steps":[{"id":"step", "nodeId":"node"}]}, "nodePayloads":{}},
            "authoredFiles":{}
        }))
        .unwrap();
        let mut metadata = json!({"_nokoRecoveryWitness": {
            "instance": null,
            "definition": document.runtime.workflow,
            "payloads": document.runtime.node_payloads,
        }});
        let workflow = WorkflowId::new("parent").unwrap();
        let step = StepId::new("step").unwrap();
        let config = json!({"workflowId":"child"});
        let authored = PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        };
        let bound = select(&document, &metadata, &workflow, &step, authored).unwrap();
        assert!(bound.sandbox.ephemeral_home);
        assert_eq!(
            bound.environment.get("SAFE").map(String::as_str),
            Some("value")
        );
        assert_eq!(bound.config, config);
        assert_eq!(bound.version.as_deref(), Some("1"));
        metadata["_nokoRecoveryWitness"]["instance"] = json!("override");
        assert!(select(&document, &metadata, &workflow, &step, authored).is_err());
        metadata["_nokoRecoveryWitness"]["instance"] = Value::Null;
        metadata["_nokoRecoveryWitness"]["definition"]["nodes"][0]["sandbox"]["ephemeralHome"] =
            json!(false);
        assert!(select(&document, &metadata, &workflow, &step, authored).is_err());
        metadata["_nokoRecoveryWitness"]["definition"] =
            serde_json::to_value(&document.runtime.workflow).unwrap();
        let wrong_config = json!({"workflowId":"other"});
        assert!(
            select(
                &document,
                &metadata,
                &workflow,
                &step,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: wrong_config.as_object()
                },
            )
            .is_err()
        );
        assert!(
            select(
                &document,
                &metadata,
                &workflow,
                &StepId::new("other").unwrap(),
                authored
            )
            .is_err()
        );
    }
}
