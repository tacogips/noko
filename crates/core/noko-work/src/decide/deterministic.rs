//! Deterministic director decisions over an immutable observation.
use crate::{
    decide::{completion::CompletionVerdict, guard::GuardViolation},
    ids::EvidenceId,
    records::{DecisionKind, WaitReason},
    task::DeterministicDirectorRules,
};
use noko_session::model::FailureKind;

/// A guard violation and evidence describing it.
#[derive(Debug, Clone)]
pub struct ObservedViolation {
    pub violation: GuardViolation,
    pub evidence_id: EvidenceId,
}
/// Inputs for one deterministic director evaluation.
#[derive(Debug, Clone)]
pub struct DirectorInput<'a> {
    pub violations: &'a [ObservedViolation],
    pub attempt_count: u64,
    pub max_attempts: Option<u64>,
    pub failure: Option<&'a FailureKind>,
    pub rejected_gate: Option<&'a str>,
    pub completion: &'a CompletionVerdict,
    pub rules: &'a DeterministicDirectorRules,
}
/// Resulting action and the evidence that caused it.
#[derive(Debug, Clone)]
pub struct DirectorAction {
    pub kind: DecisionKind,
    pub reason: String,
    pub caused_by: Vec<EvidenceId>,
}
fn rank(v: &GuardViolation) -> u8 {
    match v {
        GuardViolation::TokenBudget
        | GuardViolation::WallClockBudget
        | GuardViolation::ProposalBudget => 0,
        GuardViolation::GateVisits(_) => 1,
        GuardViolation::RepeatedFindings(_) => 2,
        GuardViolation::Inactivity => 3,
    }
}
/// Evaluate observations in stable priority order.
#[must_use]
pub fn decide(input: &DirectorInput<'_>) -> DirectorAction {
    let retry = input
        .max_attempts
        .is_none_or(|max| input.attempt_count < max);
    let mut violations: Vec<_> = input.violations.iter().collect();
    violations.sort_by(|a, b| {
        rank(&a.violation)
            .cmp(&rank(&b.violation))
            .then(a.evidence_id.cmp(&b.evidence_id))
    });
    if let Some(observed) = violations.first() {
        let kind = match observed.violation {
            GuardViolation::Inactivity if input.rules.handover_on_inactivity => {
                DecisionKind::Handover {
                    handover_reason: "inactivity".into(),
                }
            }
            GuardViolation::Inactivity if retry && input.rules.rerun_on_inactivity => {
                DecisionKind::Rerun { from_step_id: None }
            }
            _ => DecisionKind::Stop {
                violation: format!("{:?}", observed.violation),
            },
        };
        return DirectorAction {
            kind,
            reason: "guard violation".into(),
            caused_by: vec![observed.evidence_id.clone()],
        };
    }
    if retry
        && matches!(input.failure, Some(FailureKind::AdapterFailure))
        && input.rules.rerun_on_adapter_failure
        || retry
            && matches!(input.failure, Some(FailureKind::NodeTimeout))
            && input.rules.rerun_on_node_timeout
    {
        return DirectorAction {
            kind: DecisionKind::Rerun { from_step_id: None },
            reason: "attempt failed".into(),
            caused_by: vec![],
        };
    }
    if retry
        && input.rules.recover_on_gate_rejection
        && let Some(gate) = input.rejected_gate
    {
        return DirectorAction {
            kind: DecisionKind::Recover {
                from_gate_id: Some(gate.into()),
            },
            reason: "gate rejected".into(),
            caused_by: vec![],
        };
    }
    if matches!(input.completion, CompletionVerdict::Satisfied) {
        return DirectorAction {
            kind: DecisionKind::Accept,
            reason: "completion satisfied".into(),
            caused_by: vec![],
        };
    }
    let reason = if input.completion.is_only_human_accept_required() {
        "human acceptance required"
    } else {
        "no-safe-automatic-decision"
    };
    DirectorAction {
        kind: DecisionKind::Wait {
            wait: WaitReason::Human,
        },
        reason: reason.into(),
        caused_by: vec![],
    }
}
