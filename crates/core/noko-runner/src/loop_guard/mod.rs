//! Riela loop enforcement for step gates, convergence, budgets and the default
//! guard (`DeterministicWorkflowRunner+LoopPolicy.swift`).
//!
//! The semantics live in `noko-loop`; this module applies them to a session.
//! The iteration limit itself stays in the preflight step budget
//! (`maxLoopIterations`/`maxSteps`); this module only reads that budget.

mod adapt;
#[cfg(test)]
mod budget_tests;
#[cfg(test)]
mod equivalence_tests;
mod events;

use chrono::{DateTime, Utc};
use noko_loop::{
    budget::{BudgetViolationKind, enforce_before_step},
    convergence::{
        ConvergenceTracker, ConvergenceViolation, advisory_guard_fails, publication_guard,
        reconcile_review_routing,
    },
    corridor::{
        acyclic_remaining_step_bound, select_gate_corridor, should_redirect_to_reserve,
        terminal_reserve, violation_corridor,
    },
    policy::{EffectiveConvergencePolicy as Policy, effective_convergence_policy},
};
use noko_session::{
    CommunicationId, ExecutionId, ExecutionStatus, FailureKind, MessageDeliveryKind,
    MessageLifecycleStatus, SessionSnapshot, SessionStatus, WorkflowMessage,
};
use noko_workflow::{
    loop_model::Convergence,
    model::{StepId, TransitionLabel, TransitionTarget},
    step_policy,
    validate::ValidatedWorkflow,
};
use serde_json::{Map, Value, json};

pub use events::{RUN_EVENTS_KEY, run_events};
pub(crate) use noko_loop::convergence::GuardRoute;

/// Session metadata flag that turns the synthesized default guard off.
pub const DISABLE_DEFAULT_GUARD_KEY: &str = "_nokoDisableDefaultLoopGuard";
/// Metadata and payload key carrying a guard's accept-with-residual-risks outcome.
pub const OUTCOME_KEY: &str = "loopGuardOutcome";
/// Metadata key listing recorded convergence stalls.
pub const STALL_KEY: &str = "loopStall";
/// Metadata key recording the first loop budget violation.
pub const BUDGET_KEY: &str = "loopBudget";
/// Label of the route taken when the default guard stops further revision.
pub const GUARD_ROUTE_LABEL: &str = "loop_guard_terminal";
const ACCEPT_WITH_RESIDUAL_RISKS: &str = "accept-with-residual-risks";

fn policy(workflow: &ValidatedWorkflow, metadata: Option<&Value>) -> Policy {
    let disabled = metadata
        .and_then(|metadata| metadata.get(DISABLE_DEFAULT_GUARD_KEY))
        .and_then(Value::as_bool)
        == Some(true);
    effective_convergence_policy(
        workflow.definition.authored().loop_metadata.as_ref(),
        disabled,
    )
}

fn is_gate(workflow: &ValidatedWorkflow, step: &StepId) -> bool {
    workflow
        .steps
        .iter()
        .any(|item| &item.step.id == step && step_policy::is_gate_step(&item.step))
}

/// Drop one session's loop outcomes before its metadata seeds a rerun.
pub fn clear_session_state(metadata: &mut Value) {
    if let Some(object) = metadata.as_object_mut() {
        for key in [OUTCOME_KEY, STALL_KEY, BUDGET_KEY, RUN_EVENTS_KEY] {
            object.remove(key);
        }
    }
}

/// Reconcile a gate step's branch flags with its completion-review payload.
/// Returns Riela's routing diagnostic when the flags were replaced.
pub(crate) fn reconcile_routing(
    workflow: &ValidatedWorkflow,
    step: &StepId,
    metadata: Option<&Value>,
    when: &mut Map<String, Value>,
    payload: &Value,
) -> Option<String> {
    let active = workflow.definition.authored().loop_metadata.is_some()
        || matches!(policy(workflow, metadata), Policy::Default(_));
    if !active || !is_gate(workflow, step) {
        return None;
    }
    let authored = describe_flags(when);
    reconcile_review_routing(when, payload).then(|| {
        format!(
            "loop completion-review routing reconciled from {authored} to {}",
            describe_flags(when)
        )
    })
}

fn describe_flags(when: &Map<String, Value>) -> String {
    let mut flags: Vec<String> = when
        .iter()
        .map(|(name, value)| format!("{name}={}", value.as_bool() == Some(true)))
        .collect();
    flags.sort();
    flags.join(",")
}

/// Add a carried guard outcome to a later step's output.
pub(crate) fn carry_outcome(metadata: &Value, payload: &mut Value) {
    if let (Some(outcome), Some(object)) = (metadata.get(OUTCOME_KEY), payload.as_object_mut()) {
        object.insert(OUTCOME_KEY.to_owned(), outcome.clone());
    }
}

fn push_metadata(snapshot: &mut SessionSnapshot, key: &str, value: Value) {
    if !snapshot.metadata.is_object() {
        snapshot.metadata = json!({});
    }
    if !snapshot.metadata[key].is_array() {
        snapshot.metadata[key] = json!([]);
    }
    if let Some(list) = snapshot.metadata[key].as_array_mut() {
        list.push(value);
    }
}

fn set_metadata(snapshot: &mut SessionSnapshot, key: &str, value: Value) {
    if !snapshot.metadata.is_object() {
        snapshot.metadata = json!({});
    }
    snapshot.metadata[key] = value;
}

fn current_violation(
    workflow: &ValidatedWorkflow,
    snapshot: &SessionSnapshot,
    index: usize,
    intended: Option<ExecutionStatus>,
    bounds: &Convergence,
) -> Option<ConvergenceViolation> {
    adapt::visit(workflow, &snapshot.executions[index], intended)?;
    let mut tracker = ConvergenceTracker::default();
    let mut found = None;
    for (position, execution) in snapshot.executions.iter().enumerate().take(index + 1) {
        let intended = intended.filter(|_| position == index);
        let Some(visit) = adapt::visit(workflow, execution, intended) else {
            continue;
        };
        let gate_id = visit.gate_id.clone();
        let result = adapt::gate_result(visit.decision, visit);
        let violation = tracker.observe(&gate_id, &result, bounds);
        if position == index {
            found = violation;
        }
    }
    found
}

fn record_stall(
    snapshot: &mut SessionSnapshot,
    index: usize,
    violation: &ConvergenceViolation,
    action: &str,
    source: &str,
    next: Option<&StepId>,
) {
    let execution_id = snapshot.executions[index].execution_id.to_string();
    push_metadata(
        snapshot,
        STALL_KEY,
        json!({
            "executionId": execution_id,
            "gateId": violation.gate_id,
            "violationKind": adapt::kind_name(violation.kind),
            "action": action,
            "gateVisits": violation.gate_visits,
            "repeatedRounds": violation.repeated_rounds,
            "findingFingerprints": violation.fingerprints,
            "policySource": source,
            "diagnostic": adapt::diagnostic(violation),
        }),
    );
    events::loop_stall(snapshot, index, violation, action, source, next);
}

/// Evaluate convergence for the execution being published and record any stall.
pub(crate) fn on_publication(
    workflow: &ValidatedWorkflow,
    snapshot: &mut SessionSnapshot,
    index: usize,
    next: Option<&StepId>,
    label: Option<&TransitionLabel>,
) -> GuardRoute {
    let step = snapshot.executions[index].step_id.clone();
    let intended = Some(ExecutionStatus::Completed);
    let policy = policy(workflow, Some(&snapshot.metadata));
    let (Policy::Declared(bounds) | Policy::Default(bounds)) = &policy else {
        return GuardRoute::Unchanged;
    };
    if !is_gate(workflow, &step) {
        return GuardRoute::Unchanged;
    }
    let Some(violation) = current_violation(workflow, snapshot, index, intended, bounds) else {
        return GuardRoute::Unchanged;
    };
    if let Policy::Declared(convergence) = &policy {
        let route = publication_guard(&policy, true, true, None);
        let action = stall_action(convergence);
        record_stall(snapshot, index, &violation, action, "declared", next);
        return route;
    }
    let topology = adapt::topology(workflow);
    let selected: Vec<&TransitionTarget> = topology
        .graph
        .transitions
        .iter()
        .filter(|transition| transition.from_step_id == step)
        .map(|transition| &transition.target)
        .filter(|target| {
            let to = match target {
                TransitionTarget::Local { to_step_id, .. } => Some(to_step_id),
                TransitionTarget::Fanout { join_step_id, .. } => Some(join_step_id),
                _ => None,
            };
            next.is_some() && to == next && target.label() == label
        })
        .take(1)
        .collect();
    let entry = violation_corridor(&topology.graph, &topology.gates, &step, &selected)
        .map(|corridor| corridor.entry_step_id);
    let route = publication_guard(&policy, true, true, entry.as_ref());
    let Some(entry) = entry else {
        record_stall(snapshot, index, &violation, "fail", "default", None);
        return route;
    };
    record_stall(
        snapshot,
        index,
        &violation,
        ACCEPT_WITH_RESIDUAL_RISKS,
        "default",
        Some(&entry),
    );
    set_metadata(
        snapshot,
        OUTCOME_KEY,
        json!({
            "decision": ACCEPT_WITH_RESIDUAL_RISKS,
            "policySource": "default",
            "gateId": violation.gate_id,
            "violationKind": adapt::kind_name(violation.kind),
            "gateVisits": violation.gate_visits,
            "repeatedRounds": violation.repeated_rounds,
            "findingFingerprints": violation.fingerprints,
            "residualRisks": ["default loop convergence guard stopped further revision"],
        }),
    );
    route
}

fn stall_action(convergence: &Convergence) -> &'static str {
    match convergence.on_stall {
        noko_workflow::loop_model::ViolationAction::Fail => "fail",
        noko_workflow::loop_model::ViolationAction::Warn => "warn",
    }
}

/// Declared convergence after an advisory failure; true when the session must
/// fail. Riela does not run the default guard on this path.
pub(crate) fn on_advisory_failure(
    workflow: &ValidatedWorkflow,
    snapshot: &mut SessionSnapshot,
    index: usize,
) -> bool {
    let policy = policy(workflow, Some(&snapshot.metadata));
    let Policy::Declared(convergence) = &policy else {
        return false;
    };
    let step = snapshot.executions[index].step_id.clone();
    if !is_gate(workflow, &step) {
        return false;
    }
    let Some(violation) = current_violation(workflow, snapshot, index, None, convergence) else {
        return false;
    };
    let next = advisory_route(workflow, &step);
    let action = stall_action(convergence);
    record_stall(
        snapshot,
        index,
        &violation,
        action,
        "declared",
        next.as_ref(),
    );
    advisory_guard_fails(&policy, true, true)
}

/// Enforce the authored token and wall-clock budget before dispatching a step.
/// Returns true after marking the session failed.
pub(crate) fn enforce_budget(
    workflow: &ValidatedWorkflow,
    snapshot: &mut SessionSnapshot,
    visited: u64,
    now: DateTime<Utc>,
) -> bool {
    let Some(metadata) = &workflow.definition.authored().loop_metadata else {
        return false;
    };
    let attempt_number = snapshot
        .recovery_lineage
        .as_ref()
        .and_then(|lineage| lineage.attempt_number)
        .unwrap_or(1);
    let tokens = snapshot
        .executions
        .iter()
        .filter_map(|execution| u64::try_from(execution.tokens).ok())
        .fold(0_u64, u64::saturating_add);
    let elapsed = u64::try_from((now - snapshot.created_at).num_milliseconds()).ok();
    // Without recorded usage the total is unknown and never trips the bound.
    let Some(violation) = enforce_before_step(
        &metadata.budget,
        (tokens > 0).then_some(tokens),
        elapsed,
        attempt_number,
        visited,
    ) else {
        return false;
    };
    let first = snapshot.metadata.get(BUDGET_KEY).is_none();
    if first {
        events::budget_exceeded(
            snapshot,
            &metadata.budget,
            violation.kind,
            violation.fails,
            tokens,
            elapsed.unwrap_or(0),
        );
    }
    if violation.fails || first {
        let kind = match violation.kind {
            BudgetViolationKind::TokensExceeded => "tokensExceeded",
            BudgetViolationKind::WallClockExceeded => "wallClockExceeded",
            BudgetViolationKind::AttemptsExceeded => "attemptsExceeded",
        };
        set_metadata(
            snapshot,
            BUDGET_KEY,
            json!({"violationKind": kind, "action": if violation.fails { "fail" } else { "warn" }}),
        );
    }
    if violation.fails {
        snapshot.status = SessionStatus::Failed;
        snapshot.failure_kind = Some(FailureKind::BudgetExceeded);
    }
    violation.fails
}

/// Riela's terminal-step reserve: when the default guard is active and the step
/// budget is nearly spent, move the pending input to the terminal corridor.
/// Returns the corridor entry after rewriting the snapshot.
pub(crate) fn reserve_terminal_steps(
    workflow: &ValidatedWorkflow,
    snapshot: &mut SessionSnapshot,
    current: &StepId,
    visited: u64,
    maximum: u64,
    now: DateTime<Utc>,
) -> Option<StepId> {
    if !matches!(
        policy(workflow, Some(&snapshot.metadata)),
        Policy::Default(_)
    ) {
        return None;
    }
    let topology = adapt::topology(workflow);
    let corridor = select_gate_corridor(&topology.graph, &topology.gates, current, None)?;
    let length = u64::try_from(corridor.steps.len()).ok()?;
    let bound = acyclic_remaining_step_bound(&topology.graph, current)
        .and_then(|bound| u64::try_from(bound).ok());
    if !should_redirect_to_reserve(
        maximum,
        visited,
        length,
        bound,
        corridor.steps.contains(current),
    ) {
        return None;
    }
    let reserved = terminal_reserve(length);
    let entry = corridor.entry_step_id;
    let outcome = json!({
        "decision": ACCEPT_WITH_RESIDUAL_RISKS,
        "trigger": "terminal-step-reserve",
        "policySource": "step-budget",
        "stepBudget": maximum,
        "visitedSteps": visited,
        "reservedTerminalSteps": reserved,
        "residualRisks": ["step budget reserved for terminal workflow stages"],
    });
    let mut pending: Vec<usize> = (0..snapshot.messages.len())
        .filter(|&index| {
            let message = &snapshot.messages[index];
            &message.to_step_id == current
                && message.lifecycle_status == MessageLifecycleStatus::Delivered
        })
        .collect();
    pending.sort_by_key(|&index| snapshot.messages[index].created_order);
    let mut payload = Map::new();
    for &index in &pending {
        let message = &mut snapshot.messages[index];
        message.lifecycle_status = MessageLifecycleStatus::Consumed;
        if let Some(object) = message.payload.as_object() {
            payload.extend(object.clone());
        }
    }
    payload.insert(OUTCOME_KEY.to_owned(), outcome.clone());
    let latest = pending.last().map(|&index| &snapshot.messages[index]);
    let from = latest
        .map(|message| message.from_step_id.clone())
        .or_else(|| snapshot.executions.last().map(|e| e.step_id.clone()));
    let source = latest
        .map(|message| message.source_step_execution_id.clone())
        .or_else(|| snapshot.executions.last().map(|e| e.execution_id.clone()))
        .or_else(|| ExecutionId::new("terminal-step-reserve").ok())?;
    let communication_id = CommunicationId::new(format!("terminal-reserve-{source}")).ok()?;
    let created_order = snapshot
        .messages
        .iter()
        .map(|message| message.created_order)
        .max()
        .unwrap_or(0)
        .checked_add(1)?;
    snapshot.messages.push(WorkflowMessage {
        communication_id,
        from_step_id: from.unwrap_or_else(|| current.clone()),
        to_step_id: entry.clone(),
        source_step_execution_id: source,
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: Value::Object(payload),
        created_order,
        created_at: now,
        transition_condition: Some("terminal-step-reserve".to_owned()),
    });
    set_metadata(snapshot, OUTCOME_KEY, outcome);
    snapshot.current_step_id = Some(entry.clone());
    snapshot.updated_at = now;
    Some(entry)
}

/// The unlabeled local edge an advisory failure follows, if any.
pub(crate) fn advisory_route(workflow: &ValidatedWorkflow, step: &StepId) -> Option<StepId> {
    workflow
        .definition
        .transitions()
        .iter()
        .filter(|transition| &transition.from_step_id == step)
        .find_map(|transition| match &transition.target {
            TransitionTarget::Local {
                to_step_id,
                condition,
                label,
            } if label.as_ref().is_none_or(|l| l.as_str().is_empty())
                && condition.as_deref().is_none_or(str::is_empty) =>
            {
                Some(to_step_id.clone())
            }
            _ => None,
        })
}
