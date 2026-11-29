//! Pure completion evaluation over immutable attempt evidence.
use crate::{attempt::AttemptOutcome, model::AcceptanceCriterion};
use noko_session::model::SessionStatus;
use noko_workflow::loop_evidence::GateDecision;
use serde::{Deserialize, Serialize};

/// Required gate declaration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GateDeclaration {
    pub id: String,
    pub step_id: String,
    pub required: bool,
}

/// A named verification required for completion.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationRequirement {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

/// Completion requirements attached to a task.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompletionContract {
    pub gates: Vec<GateDeclaration>,
    pub verification: Vec<VerificationRequirement>,
    pub acceptance: Vec<AcceptanceCriterion>,
    pub requires_human_accept: bool,
}

/// Latest observed result for a verification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerificationOutcome {
    pub name: String,
    pub passed: bool,
}
/// Acceptance judgment from required gate output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GateAcceptance {
    pub met: bool,
}
/// Finding severity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FindingSeverity {
    Low,
    Medium,
    High,
    Critical,
}
/// Finding status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FindingStatus {
    Open,
    Resolved,
    Dismissed,
}
/// Finding linked to a gate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    pub fingerprint: String,
    pub gate_id: String,
    pub severity: FindingSeverity,
    pub status: FindingStatus,
}
impl Finding {
    /// Whether this finding blocks completion.
    #[must_use]
    pub fn blocks_completion(&self) -> bool {
        self.status == FindingStatus::Open
            && matches!(
                self.severity,
                FindingSeverity::High | FindingSeverity::Critical
            )
    }
}
/// Evidence outside the attempt outcome.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompletionLedger {
    pub verification: Vec<VerificationOutcome>,
    pub findings: Vec<Finding>,
    pub acceptance: Option<GateAcceptance>,
}
/// A requirement that has not been met.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UnmetRequirement {
    GateNotAccepted(String),
    VerificationMissing(String),
    VerificationFailed(String),
    OpenBlockingFinding(String),
    AcceptanceAbsent,
    AcceptanceNotMet,
    HumanAcceptRequired,
}
/// Completion verdict.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CompletionVerdict {
    Satisfied,
    Unmet(Vec<UnmetRequirement>),
}
impl CompletionVerdict {
    /// True when only an explicit human acceptance remains.
    #[must_use]
    pub fn is_only_human_accept_required(&self) -> bool {
        matches!(self, Self::Unmet(items) if items.as_slice() == [UnmetRequirement::HumanAcceptRequired])
    }
}
/// Evaluate the latest evidence and fail closed on required-gate blocking findings.
#[must_use]
pub fn evaluate_completion(
    contract: &CompletionContract,
    outcome: &AttemptOutcome,
    ledger: &CompletionLedger,
) -> CompletionVerdict {
    let mut unmet = Vec::new();
    if outcome.session_status != SessionStatus::Completed {
        unmet.push(UnmetRequirement::AcceptanceNotMet);
    }
    for gate in contract.gates.iter().filter(|gate| gate.required) {
        let result = outcome
            .gate_results
            .iter()
            .rev()
            .find(|result| result.gate_id == gate.id);
        let accepted = result.is_some_and(|result| {
            result.decision == GateDecision::Accepted && result.blocking_findings.is_empty()
        });
        let blocked = ledger
            .findings
            .iter()
            .any(|finding| finding.gate_id == gate.id && finding.blocks_completion());
        if !accepted || blocked {
            unmet.push(UnmetRequirement::GateNotAccepted(gate.id.clone()));
        }
    }
    for required in &contract.verification {
        match ledger
            .verification
            .iter()
            .rev()
            .find(|item| item.name == required.name)
        {
            None => unmet.push(UnmetRequirement::VerificationMissing(required.name.clone())),
            Some(item) if !item.passed => {
                unmet.push(UnmetRequirement::VerificationFailed(required.name.clone()))
            }
            Some(_) => {}
        }
    }
    for finding in ledger
        .findings
        .iter()
        .filter(|finding| finding.blocks_completion())
    {
        if !contract
            .gates
            .iter()
            .any(|gate| gate.required && gate.id == finding.gate_id)
        {
            unmet.push(UnmetRequirement::OpenBlockingFinding(
                finding.fingerprint.clone(),
            ));
        }
    }
    if !contract.acceptance.is_empty() {
        match &ledger.acceptance {
            None => unmet.push(UnmetRequirement::AcceptanceAbsent),
            Some(value) if !value.met => unmet.push(UnmetRequirement::AcceptanceNotMet),
            Some(_) => {}
        }
    }
    if contract.requires_human_accept {
        unmet.push(UnmetRequirement::HumanAcceptRequired);
    }
    if unmet.is_empty() {
        CompletionVerdict::Satisfied
    } else {
        CompletionVerdict::Unmet(unmet)
    }
}
