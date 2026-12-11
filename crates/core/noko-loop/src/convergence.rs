//! Runtime convergence tracker, publication guard and review routing.
//!
//! Riela `1ef4e014` semantics, modeled by `formal/NokoSpec/Core/LoopConvergence.lean`.
//! The sequential runner's `loop_guard` calls these functions; its
//! `equivalence_tests` cover the runner entry points against them.

use crate::{
    Convergence, GateDecision, GateResult, ViolationAction, gate::fingerprint_blocking,
    policy::EffectiveConvergencePolicy,
};
use noko_workflow::model::StepId;
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};

const MAX_REPORTED_FINGERPRINTS: usize = 8;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GateState {
    pub total_visits: u64,
    pub blocking_visit_count: u64,
    pub repeated_rounds: u64,
    pub last_rejected_fingerprints: Option<BTreeSet<String>>,
    pub triggered: bool,
}

#[derive(Debug, Clone, Default)]
pub struct ConvergenceTracker {
    pub gates: BTreeMap<String, GateState>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConvergenceViolationKind {
    GateVisitsExceeded,
    RepeatedFindingsStall,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConvergenceViolation {
    pub kind: ConvergenceViolationKind,
    pub gate_id: String,
    /// Blocking visits for a cap violation, all visits for a repetition.
    pub gate_visits: u64,
    pub repeated_rounds: u64,
    /// At most eight sorted fingerprints.
    pub fingerprints: Vec<String>,
}

impl ConvergenceTracker {
    /// Record one gate visit. A gate reports at most one violation.
    pub fn observe(
        &mut self,
        gate_id: &str,
        result: &GateResult,
        policy: &Convergence,
    ) -> Option<ConvergenceViolation> {
        let state = self.gates.entry(gate_id.to_owned()).or_default();
        state.total_visits = state.total_visits.saturating_add(1);
        let fingerprints: BTreeSet<String> = result
            .blocking_findings
            .iter()
            .map(fingerprint_blocking)
            .collect();
        let blocks = result.decision != GateDecision::Accepted;
        state.blocking_visit_count = if blocks {
            state.blocking_visit_count.saturating_add(1)
        } else {
            0
        };
        if matches!(
            result.decision,
            GateDecision::Rejected | GateDecision::NeedsWork
        ) {
            state.repeated_rounds =
                if state.last_rejected_fingerprints.as_ref() == Some(&fingerprints) {
                    state.repeated_rounds.saturating_add(1)
                } else {
                    1
                };
            state.last_rejected_fingerprints = Some(fingerprints.clone());
        } else {
            state.repeated_rounds = 0;
            state.last_rejected_fingerprints = None;
        }
        if state.triggered {
            return None;
        }
        let (kind, gate_visits) = if blocks && state.blocking_visit_count > policy.max_gate_visits {
            (
                ConvergenceViolationKind::GateVisitsExceeded,
                state.blocking_visit_count,
            )
        } else if state.repeated_rounds >= policy.max_repeated_finding_rounds {
            (
                ConvergenceViolationKind::RepeatedFindingsStall,
                state.total_visits,
            )
        } else {
            return None;
        };
        state.triggered = true;
        Some(ConvergenceViolation {
            kind,
            gate_id: gate_id.into(),
            gate_visits,
            repeated_rounds: state.repeated_rounds,
            fingerprints: fingerprints
                .into_iter()
                .take(MAX_REPORTED_FINGERPRINTS)
                .collect(),
        })
    }
}

/// What a convergence check requires of the publication being committed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuardRoute {
    /// Keep the selected route.
    Unchanged,
    /// Replace the selected route with the terminal corridor entry.
    Terminal(StepId),
    /// Commit the publication and fail the session.
    Fail,
    /// Commit the output without a route or delivery, then fail the session.
    Abandon,
}

/// Guard decision for a publishing step. `corridor_entry` is the violation
/// corridor, consulted only by the default guard.
#[must_use]
pub fn publication_guard(
    policy: &EffectiveConvergencePolicy,
    is_gate_step: bool,
    violated: bool,
    corridor_entry: Option<&StepId>,
) -> GuardRoute {
    if !is_gate_step || !violated {
        return GuardRoute::Unchanged;
    }
    match policy {
        EffectiveConvergencePolicy::Default(_) => corridor_entry
            .map_or(GuardRoute::Abandon, |entry| {
                GuardRoute::Terminal(entry.clone())
            }),
        EffectiveConvergencePolicy::Declared(convergence)
            if convergence.on_stall == ViolationAction::Fail =>
        {
            GuardRoute::Fail
        }
        _ => GuardRoute::Unchanged,
    }
}

/// After an advisory failure only declared convergence is enforced.
#[must_use]
pub fn advisory_guard_fails(
    policy: &EffectiveConvergencePolicy,
    is_gate_step: bool,
    violated: bool,
) -> bool {
    matches!(policy, EffectiveConvergencePolicy::Declared(convergence)
        if convergence.on_stall == ViolationAction::Fail)
        && is_gate_step
        && violated
}

/// Replace branch flags that contradict a completion-review payload. Returns true
/// when `when` was replaced by exactly `needs_replan` and `needs_work`.
///
/// The caller applies this only to gate steps.
pub fn reconcile_review_routing(when: &mut Map<String, Value>, payload: &Value) -> bool {
    let decision = payload.get("decision").and_then(Value::as_str);
    let goal = payload.get("goalAchieved");
    if goal.is_none() && !matches!(decision, Some("needs_work" | "needs_replan" | "accepted")) {
        return false;
    }
    let incomplete = goal.and_then(Value::as_bool) == Some(false);
    let (needs_replan, needs_work) = match decision {
        Some("needs_replan") => (true, false),
        Some("needs_work") => (false, true),
        _ => (false, incomplete),
    };
    let flag = |name: &str| when.get(name).and_then(Value::as_bool);
    let always_overrides = flag("always") == Some(true) && (needs_replan || needs_work);
    let contradicts =
        flag("needs_replan") != Some(needs_replan) || flag("needs_work") != Some(needs_work);
    if !(always_overrides || contradicts) {
        return false;
    }
    *when = Map::from_iter([
        ("needs_replan".to_owned(), Value::Bool(needs_replan)),
        ("needs_work".to_owned(), Value::Bool(needs_work)),
    ]);
    true
}
