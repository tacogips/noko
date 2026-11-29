use noko_session::model::SessionStatus;
use noko_work::attempt::AttemptOutcome;
use noko_work::decide::completion::{
    CompletionContract, CompletionLedger, CompletionVerdict, Finding, FindingSeverity,
    FindingStatus, GateDeclaration, UnmetRequirement, evaluate_completion,
};
use noko_workflow::loop_evidence::{GateDecision, GateResult, SeverityCounts};

#[test]
fn blocking_finding_prevents_required_gate_completion() {
    let contract = CompletionContract {
        gates: vec![GateDeclaration {
            id: "review".into(),
            step_id: "step".into(),
            required: true,
        }],
        ..CompletionContract::default()
    };
    let outcome = AttemptOutcome {
        session_status: SessionStatus::Completed,
        failure_kind: None,
        gate_results: vec![GateResult {
            gate_id: "review".into(),
            step_id: "step".into(),
            step_execution_id: "execution".into(),
            decision: GateDecision::Accepted,
            severity_counts: SeverityCounts::default(),
            blocking_findings: vec![],
            evidence_refs: vec![],
            rerun_policy: None,
            residual_risks: vec![],
            accepted_at: None,
            diagnostics: vec![],
        }],
        costs: vec![],
    };
    let mut ledger = CompletionLedger {
        findings: vec![Finding {
            fingerprint: "finding".into(),
            gate_id: "review".into(),
            severity: FindingSeverity::High,
            status: FindingStatus::Open,
        }],
        ..CompletionLedger::default()
    };
    assert_eq!(
        evaluate_completion(&contract, &outcome, &ledger),
        CompletionVerdict::Unmet(vec![UnmetRequirement::GateNotAccepted("review".into())])
    );
    ledger.findings[0].status = FindingStatus::Resolved;
    assert_eq!(
        evaluate_completion(&contract, &outcome, &ledger),
        CompletionVerdict::Satisfied
    );
    ledger.findings[0].status = FindingStatus::Open;
    ledger.findings[0].gate_id = "other".into();
    assert_eq!(
        evaluate_completion(&contract, &outcome, &ledger),
        CompletionVerdict::Unmet(vec![UnmetRequirement::OpenBlockingFinding(
            "finding".into()
        )])
    );
}
