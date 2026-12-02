//! Locate the workflow's selected entry step.
use noko_workflow::model::{StepRef, WorkflowDefinition};

pub(super) fn entry_step(definition: &WorkflowDefinition) -> Option<&StepRef> {
    let authored = definition.authored();
    let selected = authored
        .attributes
        .get("entryStepId")
        .or_else(|| authored.attributes.get("managerStepId"))
        .and_then(serde_json::Value::as_str);
    match selected {
        Some(id) => definition
            .steps()
            .iter()
            .find(|step| step.id.as_str() == id),
        None => definition.steps().first(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn selects_explicit_entry_before_first_step() {
        let authored = serde_json::from_value(serde_json::json!({
            "id":"fixture", "entryStepId":"second",
            "nodes":[{"id":"first","kind":"agent"},{"id":"second","kind":"agent"}],
            "steps":[{"id":"first","nodeId":"first"},{"id":"second","nodeId":"second"}]
        }))
        .unwrap();
        let definition = WorkflowDefinition::materialize(authored).unwrap();
        assert_eq!(entry_step(&definition).unwrap().id.as_str(), "second");
    }
}
