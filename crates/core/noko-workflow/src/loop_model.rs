//! Cycle-free authored loop metadata and policies.

use crate::loop_evidence::GateDecision;
use serde::{Deserialize, Serialize};

/// Response to a convergence or budget violation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ViolationAction {
    #[default]
    Fail,
    Warn,
}

/// Response when an invocation reaches its concurrency cap.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BusyAction {
    #[default]
    Fail,
    Skip,
}

/// Review gate convergence configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Convergence {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    pub max_gate_visits: u64,
    pub max_repeated_finding_rounds: u64,
    pub on_stall: ViolationAction,
}
impl Default for Convergence {
    fn default() -> Self {
        Self {
            enabled: None,
            max_gate_visits: 4,
            max_repeated_finding_rounds: 2,
            on_stall: ViolationAction::Fail,
        }
    }
}

/// Resource limits for a loop invocation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Budget {
    pub max_total_tokens: Option<u64>,
    pub max_wall_clock_ms: Option<u64>,
    pub max_session_attempts: Option<u64>,
    #[serde(default)]
    pub on_exceeded: ViolationAction,
}

/// Maximum concurrent invocations.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Concurrency {
    pub max_active: Option<u64>,
    #[serde(default)]
    pub on_busy: BusyAction,
}

/// Constraints used when accepting a gate result.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptWhen {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision: Option<GateDecision>,
    pub max_high_findings: Option<u64>,
    pub max_medium_findings: Option<u64>,
}

/// A named review gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Gate {
    pub id: String,
    pub step_id: String,
    #[serde(default)]
    pub required: bool,
    #[serde(default)]
    pub accept_when: AcceptWhen,
}

/// Role assigned to a workflow step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StepRole {
    Worker,
    ReviewGate,
    Manager,
    Terminal,
}

/// Step-level loop role and evidence labels.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepMetadata {
    pub role: Option<StepRole>,
    pub gate_id: Option<String>,
    #[serde(default)]
    pub evidence_tags: Vec<String>,
}

/// A named evidence requirement.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EvidenceRequirement {
    pub name: String,
    #[serde(default)]
    pub required: bool,
}

/// Mutation policy limits.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mutation {
    #[serde(default)]
    pub allowed_write_roots: Vec<String>,
}
/// Process policy limits.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Process {
    #[serde(default)]
    pub allow_nested: bool,
    #[serde(default)]
    pub allowed_backends: Vec<String>,
}
/// Network policy limits.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Network {
    #[serde(default)]
    pub allowed: bool,
}
/// Redaction policy limits.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Redaction {
    #[serde(default)]
    pub required: bool,
}
/// Loop policy groups.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Policies {
    #[serde(default)]
    pub mutation: Mutation,
    #[serde(default)]
    pub process: Process,
    #[serde(default)]
    pub network: Network,
    #[serde(default)]
    pub redaction: Redaction,
}

/// Notification preferences.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Notifications {
    #[serde(default)]
    pub enabled: bool,
}
/// Self-evolution preferences.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelfEvolution {
    #[serde(default)]
    pub enabled: bool,
}
/// Loop-level authored metadata.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Metadata {
    #[serde(default)]
    pub policies: Policies,
    #[serde(default)]
    pub convergence: Convergence,
    #[serde(default)]
    pub budget: Budget,
    #[serde(default)]
    pub concurrency: Concurrency,
    #[serde(default)]
    pub notifications: Notifications,
    #[serde(default)]
    pub gates: Vec<Gate>,
    #[serde(default)]
    pub evidence_requirements: Vec<EvidenceRequirement>,
    #[serde(default)]
    pub self_evolution: SelfEvolution,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn convergence_defaults_preserve_disabled_distinction() {
        let implicit: Convergence = serde_json::from_str("{}").unwrap();
        assert_eq!(implicit.enabled, None);
        assert_eq!(
            (
                implicit.max_gate_visits,
                implicit.max_repeated_finding_rounds
            ),
            (4, 2)
        );
        let disabled: Convergence = serde_json::from_str("{\"enabled\":false}").unwrap();
        assert_eq!(disabled.enabled, Some(false));
    }
}
