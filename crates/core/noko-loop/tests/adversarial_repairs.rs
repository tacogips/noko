use noko_loop::gate::{StepOutcome, fingerprint_blocking, parse_gate};
use noko_loop::{AcceptWhen, GateDecision};
use serde_json::json;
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
fn null_count_is_invalid() {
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
}
