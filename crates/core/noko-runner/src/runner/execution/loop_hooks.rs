//! Loop enforcement points of the sequential runner.
use super::*;
use crate::{loop_guard, preflight::ValidatedRun};

/// Budget and terminal-reserve checks before a new attempt. Returns true when
/// the snapshot changed and the loop must re-read it.
pub(super) fn before_step(
    validated: &ValidatedRun,
    snapshot: &mut SessionSnapshot,
    charged: u64,
    may_redirect: bool,
    runtime: &SequentialRun<'_>,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
) -> Result<bool, SequentialRunError> {
    let now = runtime.clock.now();
    let mut previous = snapshot.clone();
    if loop_guard::enforce_budget(&validated.workflow, snapshot, charged, now) {
        // The runner releases the failed session after leaving its step loop.
        return Ok(true);
    }
    // A budget warning changes metadata and must be durable before dispatch.
    if snapshot.metadata != previous.metadata {
        persist(&previous, snapshot, runtime, claim)?;
        previous.clone_from(snapshot);
    }
    let Some(current) = snapshot.current_step_id.clone() else {
        return Ok(false);
    };
    if !may_redirect {
        return Ok(false);
    }
    let maximum = fanout_budget::effective_maximum(validated.budget.maximum, snapshot);
    if loop_guard::reserve_terminal_steps(
        &validated.workflow,
        snapshot,
        &current,
        charged,
        maximum,
        now,
    )
    .is_none()
    {
        return Ok(false);
    }
    persist(&previous, snapshot, runtime, claim)?;
    Ok(true)
}

fn persist(
    previous: &SessionSnapshot,
    snapshot: &SessionSnapshot,
    runtime: &SequentialRun<'_>,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
) -> Result<(), SequentialRunError> {
    if let Some(claim) = claim {
        claim.save_claimed(previous, snapshot)?;
    } else {
        runtime.store.save(snapshot)?;
    }
    Ok(())
}

/// Apply convergence to the route being published. Returns true when the
/// session must fail once this publication is committed.
pub(super) fn apply_guard(
    validated: &ValidatedRun,
    snapshot: &mut SessionSnapshot,
    execution_index: usize,
    publication: &mut StepPublication,
) -> bool {
    record_routing_diagnostics(&mut snapshot.executions[execution_index]);
    match loop_guard::on_publication(
        &validated.workflow,
        snapshot,
        execution_index,
        publication.route.next_step_id.as_ref(),
        publication.route.transition_label.as_ref(),
    ) {
        loop_guard::GuardRoute::Unchanged => false,
        loop_guard::GuardRoute::Terminal(entry) => {
            publication.route = PublishedStepRoute {
                next_step_id: Some(entry),
                transition_label: TransitionLabel::new(loop_guard::GUARD_ROUTE_LABEL).ok(),
            };
            publication.fanout = None;
            publication.deliver_accepted_output = true;
            false
        }
        loop_guard::GuardRoute::Fail => {
            if publication.fanout.take().is_some() {
                publication.deliver_accepted_output = false;
            }
            true
        }
        loop_guard::GuardRoute::Abandon => {
            publication.route = PublishedStepRoute::default();
            publication.fanout = None;
            publication.deliver_accepted_output = false;
            true
        }
    }
}

/// Expose the staged routing corrections on the published execution, as Riela
/// does on its accepted output.
fn record_routing_diagnostics(execution: &mut StepExecution) {
    let Some(diagnostics) = execution
        .pending_route_publication()
        .and_then(|receipt| receipt.get("routingDiagnostics").cloned())
    else {
        return;
    };
    if let Some(metadata) = execution.metadata.as_object_mut() {
        metadata.insert("routingDiagnostics".into(), diagnostics);
    }
}

/// The delivery along a guard route also carries the guard outcome.
pub(super) fn carry_to_delivery(snapshot: &mut SessionSnapshot, label: Option<&TransitionLabel>) {
    if label.is_some_and(|label| label.as_str() == loop_guard::GUARD_ROUTE_LABEL)
        && let Some(message) = snapshot.messages.last_mut()
    {
        loop_guard::carry_outcome(&snapshot.metadata, &mut message.payload);
    }
}
