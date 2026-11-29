//! Strict validation of director decisions against a judged attempt.
use crate::{
    attempt::Attempt,
    decide::{
        applier::{DecisionApplication, apply_decision},
        completion::CompletionVerdict,
    },
    error::ApplicationError,
    ids::EvidenceId,
    records::{Decision, DecisionKind, WaitReason},
    task::Task,
};
use serde_json::Value;
use std::collections::HashSet;

/// An invalid director response.
#[derive(Debug, thiserror::Error)]
pub enum DirectorError {
    #[error("invalid director decision: {0}")]
    Invalid(String),
    #[error(transparent)]
    Application(#[from] ApplicationError),
}
/// Parse a decision kind with strict field checking, including nested wait fields.
pub fn parse_kind(value: &Value) -> Result<DecisionKind, DirectorError> {
    let object = value
        .as_object()
        .ok_or_else(|| DirectorError::Invalid("expected object".into()))?;
    let kind = object
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| DirectorError::Invalid("missing kind".into()))?;
    let fields: &[&str] = match kind {
        "start" | "resume" | "accept" | "cancel" => &["kind"],
        "rerun" => &["kind", "from_step_id"],
        "recover" => &["kind", "from_gate_id"],
        "replan" => &["kind", "instruction"],
        "wait" => &["kind", "wait"],
        "proposeWorkflowChange" => &["kind", "proposal"],
        "reject" => &["kind", "reason"],
        "stop" => &["kind", "violation"],
        "handover" => &["kind", "handover_reason"],
        _ => return Err(DirectorError::Invalid("unsupported kind".into())),
    };
    if object.keys().any(|key| !fields.contains(&key.as_str())) {
        return Err(DirectorError::Invalid("unknown decision field".into()));
    }
    if kind == "wait" {
        let wait = object
            .get("wait")
            .and_then(Value::as_object)
            .ok_or_else(|| DirectorError::Invalid("missing wait".into()))?;
        if wait.len() != 1 || wait.get("kind").and_then(Value::as_str) != Some("human") {
            return Err(DirectorError::Invalid(
                "only human waits are permitted".into(),
            ));
        }
    }
    serde_json::from_value(value.clone()).map_err(|error| DirectorError::Invalid(error.to_string()))
}
/// Validate evidence scope, retry admission, and applicability for a director decision.
pub fn validate(
    decision: &Decision,
    task: &Task,
    judged: &Attempt,
    completion: &CompletionVerdict,
    scoped_evidence: &[EvidenceId],
    remaining_attempts: u64,
) -> Result<DecisionApplication, DirectorError> {
    let mut seen = HashSet::new();
    if scoped_evidence.iter().any(|id| !seen.insert(id)) {
        return Err(DirectorError::Invalid("duplicate view evidence".into()));
    }
    if decision.caused_by.iter().any(|id| !seen.contains(id)) {
        return Err(DirectorError::Invalid(
            "evidence outside judged attempt".into(),
        ));
    }
    if matches!(
        decision.kind,
        DecisionKind::Rerun { .. } | DecisionKind::Recover { .. }
    ) && remaining_attempts == 0
    {
        return Err(DirectorError::Invalid("attempt budget exhausted".into()));
    }
    if matches!(&decision.kind, DecisionKind::Wait { wait } if !matches!(wait, WaitReason::Human)) {
        return Err(DirectorError::Invalid(
            "only human waits are permitted".into(),
        ));
    }
    Ok(apply_decision(decision, task, Some(judged), completion)?)
}
