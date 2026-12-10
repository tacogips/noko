//! Review gate parsing and canonical finding fingerprints.
//!
//! [`parse_gate`] backs the read-only gate views over trusted review receipts
//! (`session gates` and the GraphQL loop views). It never drives routing; the
//! runtime projection is [`crate::gate_visit`].
use crate::{AcceptWhen, BlockingFinding, GateDecision, GateResult, ReviewFinding, SeverityCounts};
use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepOutcome {
    Completed,
    AdvisoryFailed,
    Skipped,
}

fn canonical(id: &str, path: &str, message: &str) -> String {
    if !id.is_empty() && !id.starts_with("gate-policy-") {
        format!("id:{id}")
    } else {
        format!(
            "message:{path}\0{}",
            message.split_whitespace().collect::<Vec<_>>().join(" ")
        )
    }
}
#[must_use]
pub fn fingerprint(finding: &ReviewFinding) -> String {
    canonical(&finding.id, &finding.file_path, &finding.message)
}
#[must_use]
pub fn fingerprint_blocking(finding: &BlockingFinding) -> String {
    canonical(
        &finding.id,
        finding.file_path.as_deref().unwrap_or(""),
        &finding.message,
    )
}

fn decode_counts(value: Option<&Value>, diagnostics: &mut Vec<String>) -> SeverityCounts {
    let mut counts = SeverityCounts::default();
    let Some(value) = value.filter(|v| !v.is_null()) else {
        return counts;
    };
    let Some(map) = value.as_object() else {
        diagnostics.push("invalid severityCounts".into());
        return counts;
    };
    for (name, count) in [
        ("high", &mut counts.high),
        ("medium", &mut counts.medium),
        ("low", &mut counts.low),
        ("informational", &mut counts.informational),
    ] {
        if let Some(value) = map.get(name) {
            if let Some(number) = value.as_u64() {
                *count = number;
            } else {
                diagnostics.push(format!("invalid severityCounts.{name}"));
            }
        }
    }
    counts
}
fn decode_items<T: serde::de::DeserializeOwned>(
    value: Option<&Value>,
    name: &str,
    defaults: &[&str],
    diagnostics: &mut Vec<String>,
) -> Vec<T> {
    let Some(value) = value.filter(|v| !v.is_null()) else {
        return vec![];
    };
    let Some(items) = value.as_array() else {
        diagnostics.push(format!("invalid {name}"));
        return vec![];
    };
    let mut result = vec![];
    for (index, item) in items.iter().enumerate() {
        let Some(mut object) = item.as_object().cloned() else {
            diagnostics.push(format!("invalid {name}[{index}]"));
            continue;
        };
        for field in defaults {
            object
                .entry(*field)
                .or_insert_with(|| Value::String(String::new()));
        }
        match serde_json::from_value(Value::Object(object)) {
            Ok(parsed) => result.push(parsed),
            Err(_) => diagnostics.push(format!("invalid {name}[{index}]")),
        }
    }
    result
}

#[must_use]
pub fn parse_gate(output: &Value, state: StepOutcome, policy: &AcceptWhen) -> GateResult {
    let decision = if matches!(state, StepOutcome::AdvisoryFailed | StepOutcome::Skipped) {
        GateDecision::Skipped
    } else {
        match output.get("decision").and_then(Value::as_str) {
            Some("accepted") => GateDecision::Accepted,
            Some("rejected") => GateDecision::Rejected,
            Some("skipped") => GateDecision::Skipped,
            _ => GateDecision::NeedsWork,
        }
    };
    let mut diagnostics: Vec<String> = output
        .get("diagnostics")
        .cloned()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default();
    let initial_diagnostic_count = diagnostics.len();
    let severity_counts = decode_counts(output.get("severityCounts"), &mut diagnostics);
    let mut blocking_findings: Vec<BlockingFinding> = decode_items(
        output.get("blockingFindings"),
        "blockingFindings",
        &["id", "severity", "message"],
        &mut diagnostics,
    );
    let residual_risks = decode_items(
        output.get("residualRisks"),
        "residualRisks",
        &["severity", "message"],
        &mut diagnostics,
    );
    let malformed = diagnostics.len() != initial_diagnostic_count;
    if decision != GateDecision::Skipped {
        for (failed, id, message) in [
            (
                policy.decision.is_some_and(|d| d != decision),
                "gate-policy-decision",
                "Required gate decision not met",
            ),
            (
                policy
                    .max_high_findings
                    .is_some_and(|max| severity_counts.high > max),
                "gate-policy-max-high-findings",
                "High finding limit exceeded",
            ),
            (
                policy
                    .max_medium_findings
                    .is_some_and(|max| severity_counts.medium > max),
                "gate-policy-max-medium-findings",
                "Medium finding limit exceeded",
            ),
        ] {
            if failed {
                blocking_findings.push(BlockingFinding {
                    id: id.into(),
                    message: message.into(),
                    severity: "high".into(),
                    ..Default::default()
                });
            }
        }
    }
    let decision =
        if decision == GateDecision::Accepted && (!blocking_findings.is_empty() || malformed) {
            GateDecision::NeedsWork
        } else {
            decision
        };
    GateResult {
        gate_id: output
            .get("gateId")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        step_id: output
            .get("stepId")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        step_execution_id: output
            .get("stepExecutionId")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        decision,
        severity_counts,
        blocking_findings,
        evidence_refs: output
            .get("evidenceRefs")
            .cloned()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default(),
        rerun_policy: output
            .get("rerunPolicy")
            .and_then(Value::as_str)
            .map(str::to_owned),
        residual_risks,
        accepted_at: output
            .get("acceptedAt")
            .and_then(Value::as_str)
            .map(str::to_owned),
        diagnostics,
    }
}
