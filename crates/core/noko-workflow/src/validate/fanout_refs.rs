//! Validation of fanout declarations and their step references.

use super::{ValidationIssue, issue};
use crate::{fanout::FanoutDeclaration, model::WorkflowDefinition};

pub(crate) fn check_fanout_refs(
    definition: &WorkflowDefinition,
    index: usize,
    decl: &FanoutDeclaration,
    issues: &mut Vec<ValidationIssue>,
) {
    if let Err(error) = crate::fanout::validate_declaration(decl) {
        issues.push(issue(
            &format!("/transitions/{index}/fanoutDecl"),
            "invalidFanout",
            &error.to_string(),
        ));
    }
    for (i, id) in decl.include_step_outputs.iter().enumerate() {
        if !definition.steps().iter().any(|step| &step.id == id) {
            issues.push(issue(
                &format!("/transitions/{index}/fanoutDecl/includeStepOutputs/{i}"),
                "unknownStepOutput",
                "included step output references a step that does not exist",
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::StepId;
    use serde_json::json;

    #[test]
    fn reports_each_unknown_reference_at_its_index() {
        let source = serde_json::from_value(json!({
            "id": "demo", "nodes": [{"id": "known", "kind": "agent"}]
        }))
        .unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let decl = FanoutDeclaration {
            group_id: Some("g".into()),
            items_from: Some("/items".into()),
            include_step_outputs: ["missing", "known", "other"]
                .into_iter()
                .map(|id| StepId::new(id).unwrap())
                .collect(),
            ..Default::default()
        };
        let mut issues = Vec::new();
        check_fanout_refs(&definition, 3, &decl, &mut issues);
        assert_eq!(issues.len(), 2);
        assert_eq!(issues[0].code, "unknownStepOutput");
        assert_eq!(
            issues[0].path,
            "/transitions/3/fanoutDecl/includeStepOutputs/0"
        );
        assert_eq!(issues[1].code, "unknownStepOutput");
        assert_eq!(
            issues[1].path,
            "/transitions/3/fanoutDecl/includeStepOutputs/2"
        );
    }
}
