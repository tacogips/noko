//! D-P11-FANOUT-NODEFILE: a `nodeFile` branch agent is admitted exactly as an
//! inline one, from the payload that dispatch uses.
use noko_runner::runner::local_routes::LocalRoutePublisher;
use noko_workflow::{
    model::{NodeId, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::{Value, json};
use std::sync::Arc;

#[derive(Clone, Copy)]
enum Form {
    Inline,
    NodeFile,
}

/// The binding error of a two-way read-only fanout whose branch agent declares
/// `settings`, or `None` when it is admitted.
fn admission(form: Form, settings: &Value) -> Option<String> {
    let mut payload = json!({"nodeType":"agent","executionBackend":"codex-agent",
        "model":"synthetic-model","prompt":"review"});
    payload
        .as_object_mut()
        .unwrap()
        .extend(settings.as_object().unwrap().clone());
    let mut payloads = NodePayloads::new();
    let branch = match form {
        Form::Inline => {
            let mut node = payload.clone();
            let fields = node.as_object_mut().unwrap();
            for key in ["nodeType", "executionBackend", "model"] {
                fields.remove(key);
            }
            node["id"] = json!("branch");
            node["kind"] = json!("agent");
            node
        }
        Form::NodeFile => {
            payloads.insert(NodeId::new("branch").unwrap(), payload);
            json!({"id":"branch","nodeFile":"nodes/branch.json"})
        }
    };
    let workflow = json!({
        "id":"fixture",
        "nodes":[{"id":"start","kind":"agent"}, branch, {"id":"finish","kind":"projection"}],
        "steps":[{"id":"start","nodeId":"start"},{"id":"branch","nodeId":"branch"},
            {"id":"finish","nodeId":"finish"}],
        "transitions":[
            {"fromStepId":"start","target":{"kind":"fanout","targetStepId":"branch",
                "joinStepId":"finish","fanoutDecl":{"groupId":"wave","itemsFrom":"/items",
                "concurrency":2,"writeOwnership":{"mode":"read-only"}}}},
            {"fromStepId":"branch","target":{"kind":"local","toStepId":"finish"}}
        ]
    });
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(workflow).unwrap()).unwrap();
    let catalog = PluginCatalog::default();
    let validated = DefaultValidator
        .validate_with_payloads(
            definition,
            &payloads,
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    LocalRoutePublisher::new(Arc::new(validated), &payloads)
        .err()
        .map(|error| error.to_string())
}

fn both(settings: &Value) -> Option<String> {
    let inline = admission(Form::Inline, settings);
    let file = admission(Form::NodeFile, settings);
    assert_eq!(inline, file, "{settings}");
    file
}

fn proven() -> Value {
    json!({"agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}})
}

#[test]
fn inline_and_node_file_branches_get_identical_admission() {
    assert_eq!(both(&proven()), None);
    for (settings, missing) in [
        (json!({}), "agentSandbox is not"),
        (
            json!({"agentSandbox":"workspace-write","agentToolPolicy":{"preset":"none"}}),
            "agentSandbox is not",
        ),
        (
            json!({"agentSandbox":"read-only"}),
            "agentToolPolicy is absent",
        ),
        (
            json!({"agentSandbox":"read-only","agentToolPolicy":{}}),
            "agentToolPolicy",
        ),
        (
            json!({"agentSandbox":"read-only",
                "agentToolPolicy":{"preset":"none","codexArguments":["--yolo"]}}),
            "extra backend arguments",
        ),
    ] {
        let error = both(&settings).expect("must be rejected");
        assert!(
            error.contains("write_ownership_read_only_violated"),
            "{error}"
        );
        assert!(error.contains("step 'branch' (node 'branch')"), "{error}");
        assert!(error.contains(missing), "{missing}: {error}");
    }
}

#[test]
fn a_node_file_payload_that_is_not_an_agent_is_rejected() {
    let error =
        admission(Form::NodeFile, &json!({"nodeType":"command"})).expect("must be rejected");
    assert!(
        error.contains("the nodeFile payload is not an agent node"),
        "{error}"
    );
}
