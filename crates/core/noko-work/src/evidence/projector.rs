//! Projection of terminal session observations into deterministic work evidence.
use crate::{
    attempt::{AttemptOutcome, CostEvidence},
    decide::finding_merge::{Finding, Severity, Status},
    ids::AttemptId,
};
use noko_session::model::SessionSnapshot;
use noko_workflow::loop_evidence::GateResult;
use serde_json::Value;

/// Evidence projected with a stable identifier.
#[derive(Debug, Clone, PartialEq)]
pub struct ProjectedEvidence {
    pub id: String,
    pub kind: String,
    pub payload: Value,
}
/// Deterministic projection for one attempt.
#[derive(Debug, Clone, PartialEq)]
pub struct Projection {
    pub outcome: AttemptOutcome,
    pub evidence: Vec<ProjectedEvidence>,
    pub findings: Vec<Finding>,
    pub lineage_decision_id: Option<String>,
}
/// A projection cannot be formed from an unfinished session or invalid gate data.
#[derive(Debug, thiserror::Error)]
pub enum ProjectionError {
    #[error("session is not terminal")]
    Nonterminal,
    #[error("invalid evidence: {0}")]
    InvalidEvidence(String),
}
/// Project terminal session state and caller-supplied canonical gate results.
pub fn project(
    attempt_id: &AttemptId,
    snapshot: &SessionSnapshot,
    gates: &[GateResult],
) -> Result<Projection, ProjectionError> {
    if !snapshot.status.is_terminal() {
        return Err(ProjectionError::Nonterminal);
    }
    let mut evidence = Vec::new();
    let mut costs = Vec::new();
    for (index, execution) in snapshot.executions.iter().enumerate() {
        let payload = serde_json::to_value(execution)
            .map_err(|error| ProjectionError::InvalidEvidence(error.to_string()))?;
        evidence.push(ProjectedEvidence {
            id: format!("evidence-{attempt_id}-execution-{index}"),
            kind: "execution".into(),
            payload,
        });
        costs.push(CostEvidence {
            step_execution_id: execution.execution_id.to_string(),
            backend: execution.backend.clone(),
            model: None,
            input_tokens: None,
            output_tokens: None,
            total_tokens: u64::try_from(execution.tokens).ok(),
            duration_ms: u64::try_from(execution.duration_ms).ok(),
            diagnostics: Vec::new(),
        });
    }
    let mut findings = Vec::new();
    for (index, gate) in gates.iter().enumerate() {
        let payload = serde_json::to_value(gate)
            .map_err(|error| ProjectionError::InvalidEvidence(error.to_string()))?;
        evidence.push(ProjectedEvidence {
            id: format!("evidence-{attempt_id}-gate-{index}"),
            kind: "gate".into(),
            payload,
        });
        for finding in &gate.blocking_findings {
            findings.push(Finding {
                fingerprint: format!("{}:{}", gate.gate_id, finding.id),
                severity: Severity::from_external(&finding.severity),
                status: Status::Open,
                gate_id: Some(gate.gate_id.clone()),
                source_step_execution_id: Some(gate.step_execution_id.clone()),
                target_step_id: None,
                file_path: finding.file_path.clone(),
                line: finding.line,
                message: Some(finding.message.clone()),
                feedback: None,
            });
        }
    }
    Ok(Projection {
        outcome: AttemptOutcome {
            session_status: snapshot.status,
            failure_kind: snapshot.failure_kind.clone(),
            gate_results: gates.to_vec(),
            costs,
        },
        evidence,
        findings,
        lineage_decision_id: snapshot
            .recovery_lineage
            .as_ref()
            .map(|_| format!("decision-{attempt_id}-lineage")),
    })
}
