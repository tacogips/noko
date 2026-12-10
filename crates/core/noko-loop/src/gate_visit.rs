//! Runtime gate visit projection (Riela `LoopGatePayloadParser`).
//!
//! This differs on purpose from [`crate::gate::parse_gate`], which projects
//! trusted review receipts for the read-only gate views. Convergence uses only
//! the visits defined here: an output carrying a `loopGate` object, or a gate
//! step that was skipped or failed as advisory.

use crate::{BlockingFinding, Gate, GateDecision};
use serde_json::{Map, Value};

#[derive(Debug, Clone, PartialEq)]
pub struct GateVisit {
    pub gate_id: String,
    pub decision: GateDecision,
    pub findings: Vec<BlockingFinding>,
}

/// One execution as seen by the gate projection.
#[derive(Debug, Clone, Copy)]
pub struct GateExecution<'a> {
    pub accepted_output: Option<&'a Value>,
    pub step_id: &'a str,
    /// `gateId` authored on the step.
    pub step_gate_id: Option<&'a str>,
    pub is_gate_step: bool,
    pub skipped: bool,
    pub advisory_failed: bool,
}

/// An absent or unknown decision needs work.
#[must_use]
pub fn gate_decision_of_text(text: Option<&str>) -> GateDecision {
    match text {
        Some("accepted") => GateDecision::Accepted,
        Some("rejected") => GateDecision::Rejected,
        Some("skipped") => GateDecision::Skipped,
        _ => GateDecision::NeedsWork,
    }
}

fn decision_name(decision: GateDecision) -> &'static str {
    match decision {
        GateDecision::Accepted => "accepted",
        GateDecision::Rejected => "rejected",
        GateDecision::NeedsWork => "needs_work",
        GateDecision::Skipped => "skipped",
    }
}

/// Apply the required gate with the visit's id: record one synthetic finding per
/// violated constraint and turn an accepted visit into a rejection.
#[must_use]
pub fn normalize_gate_visit(
    mut visit: GateVisit,
    high: u64,
    medium: u64,
    gates: &[Gate],
) -> GateVisit {
    let Some(gate) = gates
        .iter()
        .find(|gate| gate.required && gate.id == visit.gate_id)
    else {
        return visit;
    };
    let mut violations = Vec::new();
    if let Some(expected) = gate.accept_when.decision
        && visit.decision != expected
    {
        violations.push((
            "decision",
            "high",
            format!(
                "required loop gate '{}' expected decision {} but got {}",
                gate.id,
                decision_name(expected),
                decision_name(visit.decision)
            ),
        ));
    }
    for (maximum, count, name, id) in [
        (
            gate.accept_when.max_high_findings,
            high,
            "high",
            "max-high-findings",
        ),
        (
            gate.accept_when.max_medium_findings,
            medium,
            "medium",
            "max-medium-findings",
        ),
    ] {
        if let Some(maximum) = maximum
            && count > maximum
        {
            violations.push((
                id,
                name,
                format!(
                    "required loop gate '{}' has {count} {name} findings; maximum is {maximum}",
                    gate.id
                ),
            ));
        }
    }
    if violations.is_empty() {
        return visit;
    }
    if visit.decision == GateDecision::Accepted {
        visit.decision = GateDecision::Rejected;
    }
    visit.findings.extend(
        violations
            .into_iter()
            .map(|(id, severity, message)| BlockingFinding {
                id: format!("gate-policy-{}-{id}", gate.id),
                severity: severity.into(),
                message,
                ..Default::default()
            }),
    );
    visit
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_owned)
}

/// Findings without both a severity and a message are dropped.
fn findings(value: Option<&Value>) -> Vec<BlockingFinding> {
    value
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|item| {
            Some(BlockingFinding {
                id: text(item, "id").unwrap_or_default(),
                severity: text(item, "severity")?,
                file_path: text(item, "filePath"),
                message: text(item, "message")?,
                ..Default::default()
            })
        })
        .collect()
}

/// The gate visit recorded by one execution, if any.
#[must_use]
pub fn project_gate_visit(execution: GateExecution<'_>, gates: &[Gate]) -> Option<GateVisit> {
    let fallback = execution.step_gate_id.unwrap_or(execution.step_id);
    let empty = Map::new();
    if let Some(payload) = execution
        .accepted_output
        .and_then(|output| output.get("loopGate"))
        .filter(|payload| payload.is_object())
    {
        let severity = payload
            .get("severityCounts")
            .and_then(Value::as_object)
            .unwrap_or(&empty);
        let count = |name: &str| severity.get(name).and_then(Value::as_u64).unwrap_or(0);
        let visit = GateVisit {
            gate_id: text(payload, "gateId").unwrap_or_else(|| fallback.to_owned()),
            decision: gate_decision_of_text(payload.get("decision").and_then(Value::as_str)),
            findings: findings(payload.get("blockingFindings")),
        };
        return Some(normalize_gate_visit(
            visit,
            count("high"),
            count("medium"),
            gates,
        ));
    }
    if !execution.is_gate_step || !(execution.skipped || execution.advisory_failed) {
        return None;
    }
    let visit = GateVisit {
        gate_id: fallback.to_owned(),
        decision: GateDecision::Skipped,
        findings: Vec::new(),
    };
    Some(normalize_gate_visit(visit, 0, 0, gates))
}
