//! Monotonic budget evaluation.
use crate::{Budget, ViolationAction};
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum BudgetPhase {
    Entry,
    #[default]
    StepBoundary,
}
#[derive(Debug, Clone, Copy, Default)]
pub struct Usage {
    pub phase: BudgetPhase,
    pub total_tokens: Option<u64>,
    pub wall_clock_ms: Option<u64>,
    pub attempt_number: u64,
}
#[derive(Debug, Clone, Copy, Default)]
pub struct BudgetState {
    pub emitted: bool,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BudgetViolationKind {
    TokensExceeded,
    WallClockExceeded,
    AttemptsExceeded,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BudgetViolation {
    pub kind: BudgetViolationKind,
    pub action: ViolationAction,
}
fn exceeds(limit: Option<u64>, usage: Option<u64>) -> bool {
    limit.zip(usage).is_some_and(|(l, u)| u > l)
}
pub fn evaluate_budget(
    budget: &Budget,
    usage: &Usage,
    state: &mut BudgetState,
) -> Option<BudgetViolation> {
    if state.emitted {
        return None;
    }
    let kind = match usage.phase {
        BudgetPhase::Entry if exceeds(budget.max_session_attempts, Some(usage.attempt_number)) => {
            BudgetViolationKind::AttemptsExceeded
        }
        BudgetPhase::StepBoundary if exceeds(budget.max_total_tokens, usage.total_tokens) => {
            BudgetViolationKind::TokensExceeded
        }
        BudgetPhase::StepBoundary if exceeds(budget.max_wall_clock_ms, usage.wall_clock_ms) => {
            BudgetViolationKind::WallClockExceeded
        }
        _ => return None,
    };
    state.emitted = true;
    Some(BudgetViolation {
        kind,
        action: budget.on_exceeded,
    })
}

/// A violation seen before a step and whether it ends the session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BudgetEnforcement {
    pub kind: BudgetViolationKind,
    pub fails: bool,
}

/// Runtime enforcement before a step: the attempt bound first, then tokens and
/// wall clock once `visited` steps have run. The attempt bound always fails.
#[must_use]
pub fn enforce_before_step(
    budget: &Budget,
    total_tokens: Option<u64>,
    wall_clock_ms: Option<u64>,
    attempt_number: u64,
    visited: u64,
) -> Option<BudgetEnforcement> {
    let mut usage = Usage {
        phase: BudgetPhase::Entry,
        total_tokens,
        wall_clock_ms,
        attempt_number,
    };
    let mut state = BudgetState::default();
    let entry = evaluate_budget(budget, &usage, &mut state);
    usage.phase = BudgetPhase::StepBoundary;
    let violation = entry.or_else(|| {
        (visited > 0)
            .then(|| evaluate_budget(budget, &usage, &mut state))
            .flatten()
    })?;
    Some(BudgetEnforcement {
        kind: violation.kind,
        fails: violation.kind == BudgetViolationKind::AttemptsExceeded
            || violation.action == ViolationAction::Fail,
    })
}
