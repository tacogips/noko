use super::*;
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{DefaultValidator, PluginCatalog, ValidationContext},
};
use serde_json::json;

/// Riela's `rerunGraphDestination`: only the resume step of a transition into
/// another workflow, and only the join of an external fanout, stay in this graph
/// even when the callee entry shares a local step ID.
#[test]
fn other_workflow_entries_are_not_local_destinations() {
    let steps = json!([
        {"id":"call","nodeId":"n","transitions":[
            {"toStepId":"shadow","toWorkflowId":"other","resumeStepId":"resume"}]},
        {"id":"resume","nodeId":"n","transitions":[
            {"toStepId":"shadow","toWorkflowId":"other",
             "fanout":{"groupId":"g","itemsFrom":"/items","joinStepId":"join"}}]},
        {"id":"join","nodeId":"n","transitions":[
            {"toStepId":"branch",
             "fanout":{"groupId":"h","itemsFrom":"/items","joinStepId":"end"}}]},
        {"id":"branch","nodeId":"n"},
        {"id":"end","nodeId":"n"},
        {"id":"shadow","nodeId":"n"}
    ]);
    let authored =
        serde_json::from_value(json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],"steps":steps}))
            .unwrap();
    let workflow = DefaultValidator
        .validate_with_payloads(
            WorkflowDefinition::materialize(authored).unwrap(),
            &Default::default(),
            &ValidationContext {
                catalog: &PluginCatalog::default(),
                actions: &[],
            },
        )
        .unwrap();
    let reachable = reachable_steps(&workflow, &StepId::new("call").unwrap()).unwrap();
    let names: Vec<_> = reachable.iter().map(StepId::as_str).collect();
    assert_eq!(names, ["branch", "call", "end", "join", "resume"]);
}
