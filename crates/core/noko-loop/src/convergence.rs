//! Convergence and review-routing decisions.
use crate::{Convergence, GateDecision, GateResult, gate::fingerprint_blocking};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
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
    pub fingerprints: Vec<String>,
}
impl ConvergenceTracker {
    pub fn observe(
        &mut self,
        gate_id: &str,
        result: &GateResult,
        policy: &Convergence,
    ) -> Option<ConvergenceViolation> {
        let state = self.gates.entry(gate_id.to_owned()).or_default();
        state.total_visits = state.total_visits.saturating_add(1);
        match result.decision {
            GateDecision::Accepted => {
                state.repeated_rounds = 0;
                state.last_rejected_fingerprints = None;
                None
            }
            GateDecision::Skipped => None,
            GateDecision::Rejected | GateDecision::NeedsWork => {
                let fps: BTreeSet<_> = result
                    .blocking_findings
                    .iter()
                    .map(fingerprint_blocking)
                    .collect();
                state.blocking_visit_count = state.blocking_visit_count.saturating_add(1);
                state.repeated_rounds = if state.last_rejected_fingerprints.as_ref() == Some(&fps) {
                    state.repeated_rounds.saturating_add(1)
                } else {
                    1
                };
                state.last_rejected_fingerprints = Some(fps.clone());
                let kind = if state.blocking_visit_count >= policy.max_gate_visits {
                    Some(ConvergenceViolationKind::GateVisitsExceeded)
                } else if state.repeated_rounds >= policy.max_repeated_finding_rounds {
                    Some(ConvergenceViolationKind::RepeatedFindingsStall)
                } else {
                    None
                };
                if state.triggered {
                    return None;
                }
                kind.map(|kind| {
                    state.triggered = true;
                    ConvergenceViolation {
                        kind,
                        gate_id: gate_id.into(),
                        fingerprints: fps.into_iter().take(8).collect(),
                    }
                })
            }
        }
    }
}
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RoutingFlags {
    pub always: bool,
    pub needs_work: bool,
    pub needs_replan: bool,
    pub accepted: bool,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoutingReconciliation {
    pub flags: RoutingFlags,
    pub diagnostics: Vec<String>,
}
#[must_use]
pub fn reconcile_review_routing(output: &Value, flags: &RoutingFlags) -> RoutingReconciliation {
    let mut flags = flags.clone();
    let mut diagnostics = vec![];
    let decision = output.get("decision").and_then(Value::as_str);
    let review_decision = matches!(decision, Some("needs_work" | "needs_replan" | "accepted"));
    let needs_work = if review_decision {
        decision == Some("needs_work")
    } else {
        output
            .get("needs_work")
            .and_then(Value::as_bool)
            .unwrap_or(flags.needs_work)
    };
    let needs_replan = if review_decision {
        decision == Some("needs_replan")
    } else {
        output
            .get("needs_replan")
            .and_then(Value::as_bool)
            .unwrap_or(flags.needs_replan)
    };
    let accepted = if review_decision {
        decision == Some("accepted")
    } else {
        output
            .get("goalAchieved")
            .and_then(Value::as_bool)
            .unwrap_or(flags.accepted)
    };
    for (field, desired, name) in [
        (&mut flags.needs_work, needs_work, "needs_work"),
        (&mut flags.needs_replan, needs_replan, "needs_replan"),
        (
            &mut flags.accepted,
            accepted && !needs_work && !needs_replan,
            "accepted",
        ),
    ] {
        if *field != desired {
            *field = desired;
            diagnostics.push(format!("corrected {name} routing flag"));
        }
    }
    if (flags.needs_work || flags.needs_replan) && flags.always {
        flags.always = false;
        diagnostics.push("corrected always routing flag".into());
    }
    RoutingReconciliation { flags, diagnostics }
}
