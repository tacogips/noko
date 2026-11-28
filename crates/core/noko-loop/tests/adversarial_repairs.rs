use noko_loop::corridor::{
    collect_gate_step_ids, evaluate_terminal_corridor_reserve, select_definition_terminal_corridor,
    select_terminal_corridor_excluding_gates,
};
use noko_loop::gate::{StepOutcome, fingerprint_blocking, parse_gate};
use noko_loop::{AcceptWhen, GateDecision, StepMetadata, StepRole};
use noko_workflow::model::{AuthoredWorkflow, StepId, WorkflowDefinition, WorkflowGraph};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
fn id(value: &str) -> StepId {
    StepId::new(value).unwrap()
}
fn definition(gate_steps: &[&str]) -> WorkflowDefinition {
    let gates: Vec<_> = gate_steps
        .iter()
        .enumerate()
        .map(|(i, step)| json!({"id":format!("g{i}"),"stepId":step}))
        .collect();
    let authored: AuthoredWorkflow = serde_json::from_value(json!({"id":"workflow", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"review","nodeId":"n","transitions":[{"toStepId":"wrapup"}]},{"id":"wrapup","nodeId":"n","transitions":[{"toStepId":"finish"}]},{"id":"finish","nodeId":"n"}],"loop":{"gates":gates}})).unwrap();
    WorkflowDefinition::materialize(authored).unwrap()
}
#[test]
fn already_executed_gate_allows_only_gate_free_terminal_corridor() {
    let def = definition(&["review"]);
    let graph = WorkflowGraph {
        steps: def.steps().iter().map(|step| step.id.clone()).collect(),
        transitions: def.transitions().to_vec(),
    };
    let selected = vec![def.transitions()[0].target.clone()];
    let roles = BTreeMap::from([(
        id("review"),
        StepMetadata {
            role: Some(StepRole::ReviewGate),
            ..Default::default()
        },
    )]);
    for selection in [None, Some(selected.as_slice())] {
        for (metadata, typed) in [
            (def.authored().loop_metadata.as_ref(), None),
            (None, Some(&roles)),
        ] {
            let gates = collect_gate_step_ids(metadata, typed);
            let corridor =
                select_terminal_corridor_excluding_gates(&graph, &id("review"), selection, &gates)
                    .unwrap();
            assert_eq!(corridor.steps, vec![id("wrapup"), id("finish")]);
        }
        assert!(
            select_definition_terminal_corridor(&def, &id("review"), selection, Some(&roles))
                .is_some()
        );
        for (remaining, redirect) in [(3, true), (4, false)] {
            let evaluation = evaluate_terminal_corridor_reserve(
                &def,
                &id("review"),
                selection,
                Some(&roles),
                remaining,
            );
            assert_eq!(evaluation.route, "loop_guard_terminal");
            assert_eq!(evaluation.reserve, Some(3));
            assert_eq!(evaluation.redirect, redirect);
        }
    }
    for extra_gate in ["wrapup", "finish"] {
        let gates = BTreeSet::from([id("review"), id(extra_gate)]);
        for selection in [None, Some(selected.as_slice())] {
            assert!(
                select_terminal_corridor_excluding_gates(&graph, &id("review"), selection, &gates)
                    .is_none()
            );
        }
    }
    let sink = WorkflowGraph {
        steps: vec![id("review")],
        transitions: vec![],
    };
    assert!(
        select_terminal_corridor_excluding_gates(
            &sink,
            &id("review"),
            None,
            &BTreeSet::from([id("review")])
        )
        .is_none()
    );
}
#[test]
fn partial_counts_and_itemwise_findings_preserve_blocking_evidence() {
    let result = parse_gate(
        &json!({"decision":"accepted", "severityCounts":{"high":1}, "blockingFindings":[{"message":"first finding"},{"id":"second","severity":"high","message":"second finding"}], "residualRisks":[{"message":"risk one"},{"severity":"low","message":"risk two"}]}),
        StepOutcome::Completed,
        &AcceptWhen {
            max_high_findings: Some(0),
            ..Default::default()
        },
    );
    assert_eq!(result.decision, GateDecision::NeedsWork);
    assert_eq!(
        (
            result.severity_counts.high,
            result.severity_counts.medium,
            result.severity_counts.low
        ),
        (1, 0, 0)
    );
    assert_eq!(result.blocking_findings.len(), 3);
    assert!(
        result
            .blocking_findings
            .iter()
            .any(|f| f.id == "gate-policy-max-high-findings")
    );
    assert_eq!(
        fingerprint_blocking(&result.blocking_findings[0]),
        "message:\0first finding"
    );
    assert_eq!(
        fingerprint_blocking(&result.blocking_findings[1]),
        "id:second"
    );
    assert_eq!(result.residual_risks.len(), 2);
    assert!(result.diagnostics.is_empty());
}
#[test]
fn malformed_review_data_fails_closed_and_retains_valid_items() {
    let output = json!({"decision":"accepted", "severityCounts":{"high":"bad", "medium":2}, "blockingFindings":[{"message":"kept"}, 9, {"id":false}], "residualRisks":[{"message":"kept risk"}, false], "diagnostics":["original"]});
    let parsed = parse_gate(&output, StepOutcome::Completed, &AcceptWhen::default());
    assert_eq!(parsed.decision, GateDecision::NeedsWork);
    assert_eq!(parsed.severity_counts.medium, 2);
    assert_eq!(parsed.blocking_findings.len(), 1);
    assert_eq!(parsed.residual_risks.len(), 1);
    for expected in [
        "original",
        "invalid severityCounts.high",
        "invalid blockingFindings[1]",
        "invalid blockingFindings[2]",
        "invalid residualRisks[1]",
    ] {
        assert!(parsed.diagnostics.iter().any(|d| d == expected));
    }
    let malformed = parse_gate(
        &json!({"decision":"accepted", "severityCounts":[], "blockingFindings":{}, "residualRisks":"bad"}),
        StepOutcome::Completed,
        &AcceptWhen::default(),
    );
    assert_eq!(malformed.decision, GateDecision::NeedsWork);
    assert_eq!(malformed.diagnostics.len(), 3);
    let skipped = parse_gate(&output, StepOutcome::Skipped, &AcceptWhen::default());
    assert_eq!(skipped.decision, GateDecision::Skipped);
}

#[test]
fn null_count_is_invalid_and_reserve_helpers_match_evaluator() {
    use noko_loop::corridor::should_redirect_to_reserve;
    let parsed = parse_gate(
        &json!({"decision":"accepted","severityCounts":{"high":null}}),
        StepOutcome::Completed,
        &AcceptWhen::default(),
    );
    assert_eq!(parsed.decision, GateDecision::NeedsWork);
    assert!(
        parsed
            .diagnostics
            .iter()
            .any(|item| item == "invalid severityCounts.high")
    );
    assert!(should_redirect_to_reserve(3, 2));
    assert!(!should_redirect_to_reserve(4, 2));
    let typed_only = definition(&[]);
    let roles = BTreeMap::from([(
        id("review"),
        StepMetadata {
            role: Some(StepRole::ReviewGate),
            ..Default::default()
        },
    )]);
    let evaluation =
        evaluate_terminal_corridor_reserve(&typed_only, &id("review"), None, Some(&roles), 3);
    assert_eq!(evaluation.route, "loop_guard_terminal");
    assert_eq!(evaluation.reserve, Some(3));
    assert!(evaluation.redirect);
    for gate in ["wrapup", "finish"] {
        let chained = definition(&["review", gate]);
        let evaluation = evaluate_terminal_corridor_reserve(&chained, &id("review"), None, None, 3);
        assert_eq!(evaluation.route, "loop_stall");
        assert_eq!(evaluation.reserve, None);
        assert!(!evaluation.redirect);
    }
    let authored: AuthoredWorkflow = serde_json::from_value(json!({"id":"sink", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"review","nodeId":"n"}], "loop":{"gates":[{"id":"g", "stepId":"review"}]}})).unwrap();
    let sink = WorkflowDefinition::materialize(authored).unwrap();
    let evaluation = evaluate_terminal_corridor_reserve(&sink, &id("review"), None, None, 3);
    assert_eq!(evaluation.route, "loop_stall");
    assert_eq!(evaluation.reserve, None);
    assert!(!evaluation.redirect);
}
