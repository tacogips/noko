//! Deterministic guard evaluation over injected observations.
use std::collections::BTreeMap;

/// Limits for a task's observed work.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuardPolicy {
    pub max_tokens: Option<u64>,
    pub max_wall_clock_ms: Option<u64>,
    pub max_proposals: Option<u64>,
    pub max_gate_visits: Option<u64>,
    pub max_finding_rounds: Option<u64>,
    pub stall_timeout_ms: Option<u64>,
    pub heartbeat_backends: Vec<String>,
}

/// Observations supplied by the caller, with no ambient clock access.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuardSnapshot {
    pub tokens: u64,
    pub wall_clock_ms: u64,
    pub proposals: u64,
    pub gate_visits: BTreeMap<String, u64>,
    pub finding_rounds: BTreeMap<String, u64>,
    pub backend: String,
    pub idle_ms: u64,
}

/// An exceeded guard limit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuardViolation {
    TokenBudget,
    WallClockBudget,
    ProposalBudget,
    GateVisits(String),
    RepeatedFindings(String),
    Inactivity,
}

/// Evaluate all guards in deterministic order.
#[must_use]
pub fn evaluate_guards(policy: &GuardPolicy, snapshot: &GuardSnapshot) -> Vec<GuardViolation> {
    let mut result = Vec::new();
    if policy
        .max_tokens
        .is_some_and(|limit| snapshot.tokens >= limit)
    {
        result.push(GuardViolation::TokenBudget);
    }
    if policy
        .max_wall_clock_ms
        .is_some_and(|limit| snapshot.wall_clock_ms >= limit)
    {
        result.push(GuardViolation::WallClockBudget);
    }
    if policy
        .max_proposals
        .is_some_and(|limit| snapshot.proposals >= limit)
    {
        result.push(GuardViolation::ProposalBudget);
    }
    if let Some(limit) = policy.max_gate_visits {
        result.extend(
            snapshot
                .gate_visits
                .iter()
                .filter(|(_, visits)| **visits > limit)
                .map(|(gate, _)| GuardViolation::GateVisits(gate.clone())),
        );
    }
    if let Some(limit) = policy.max_finding_rounds {
        result.extend(
            snapshot
                .finding_rounds
                .iter()
                .filter(|(_, rounds)| **rounds >= limit)
                .map(|(gate, _)| GuardViolation::RepeatedFindings(gate.clone())),
        );
    }
    let sdk = snapshot.backend.starts_with("official/") && snapshot.backend.ends_with("-sdk");
    if !sdk
        && policy.heartbeat_backends.contains(&snapshot.backend)
        && policy
            .stall_timeout_ms
            .is_some_and(|limit| snapshot.idle_ms >= limit)
    {
        result.push(GuardViolation::Inactivity);
    }
    result
}
