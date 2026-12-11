//! Run events for loop stalls and budget violations, kept on the session so
//! that a host can emit each one after it is durable.

use noko_loop::{budget::BudgetViolationKind, convergence::ConvergenceViolation};
use noko_session::{BudgetExceededEvent, LoopStallEvent, RunEvent, SessionSnapshot};
use noko_workflow::{loop_model::Budget, model::StepId};
use serde_json::{Value, json};

/// Session metadata key listing the loop run events in emission order.
pub const RUN_EVENTS_KEY: &str = "runEvents";

/// Executions this session ran itself, excluding imported history.
fn node_executions(snapshot: &SessionSnapshot) -> u64 {
    let count = snapshot
        .executions
        .iter()
        .filter(|execution| execution.imported_from().is_none())
        .count();
    u64::try_from(count).unwrap_or(u64::MAX)
}

fn push(snapshot: &mut SessionSnapshot, event: &RunEvent) {
    // Serializing a plain data event cannot fail.
    if let Ok(value) = serde_json::to_value(event) {
        super::push_metadata(snapshot, RUN_EVENTS_KEY, value);
    }
}

pub(super) fn loop_stall(
    snapshot: &mut SessionSnapshot,
    index: usize,
    violation: &ConvergenceViolation,
    action: &str,
    source: &str,
    next: Option<&StepId>,
) {
    let execution = &snapshot.executions[index];
    let event = RunEvent::LoopStall(LoopStallEvent {
        workflow_id: snapshot.workflow_id.to_string(),
        session_id: snapshot.session_id.to_string(),
        status: snapshot.status,
        current_step_id: next.map(ToString::to_string),
        step_id: execution.step_id.to_string(),
        node_id: execution.node_id.to_string(),
        execution_id: execution.execution_id.to_string(),
        loop_stall_gate_id: violation.gate_id.clone(),
        loop_stall_violation_kind: super::adapt::kind_name(violation.kind).to_owned(),
        loop_stall_action: action.to_owned(),
        loop_stall_gate_visits: violation.gate_visits,
        loop_stall_repeated_rounds: violation.repeated_rounds,
        loop_stall_fingerprints: violation.fingerprints.clone(),
        loop_stall_policy_source: source.to_owned(),
        node_executions: node_executions(snapshot),
    });
    push(snapshot, &event);
}

/// Riela emits no event for the session-attempt bound.
pub(super) fn budget_exceeded(
    snapshot: &mut SessionSnapshot,
    budget: &Budget,
    kind: BudgetViolationKind,
    fails: bool,
    tokens: u64,
    elapsed_ms: u64,
) {
    let (diagnostic, consumed, max_tokens, elapsed, max_ms) = match kind {
        BudgetViolationKind::TokensExceeded => {
            let Some(maximum) = budget.max_total_tokens else {
                return;
            };
            (
                format!(
                    "loop budget exceeded: {tokens} total tokens consumed; maximum is {maximum}"
                ),
                Some(tokens),
                Some(maximum),
                None,
                None,
            )
        }
        BudgetViolationKind::WallClockExceeded => {
            let Some(maximum) = budget.max_wall_clock_ms else {
                return;
            };
            (
                format!(
                    "loop budget exceeded: session wall-clock {elapsed_ms}ms; maximum is {maximum}ms"
                ),
                None,
                None,
                Some(elapsed_ms),
                Some(maximum),
            )
        }
        BudgetViolationKind::AttemptsExceeded => return,
    };
    let event = RunEvent::BudgetExceeded(BudgetExceededEvent {
        workflow_id: snapshot.workflow_id.to_string(),
        session_id: snapshot.session_id.to_string(),
        status: snapshot.status,
        current_step_id: snapshot.current_step_id.as_ref().map(ToString::to_string),
        loop_budget_diagnostic: diagnostic,
        loop_budget_action: if fails { "fail" } else { "warn" }.to_owned(),
        loop_budget_consumed_tokens: consumed,
        loop_budget_max_total_tokens: max_tokens,
        loop_budget_elapsed_ms: elapsed,
        loop_budget_max_wall_clock_ms: max_ms,
        node_executions: node_executions(snapshot),
    });
    push(snapshot, &event);
}

/// Recorded run events, oldest first.
#[must_use]
pub fn run_events(metadata: &Value) -> Vec<RunEvent> {
    metadata
        .get(RUN_EVENTS_KEY)
        .unwrap_or(&json!([]))
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|value| serde_json::from_value(value.clone()).ok())
        .collect()
}
