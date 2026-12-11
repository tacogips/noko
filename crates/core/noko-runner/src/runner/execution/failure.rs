//! Settlement of a failed step attempt: watchdog rerun, advisory skip or failure.
use super::*;
use noko_workflow::{
    step_policy::{self, StepFailurePolicy},
    validate::ValidatedWorkflow,
};

/// How the sequential loop proceeds after a failed attempt was persisted.
pub(super) enum Settled {
    Continue,
    Returned(Box<SessionSnapshot>),
    Fatal(StepFailure),
}

/// The attempt being settled and the stores that own it.
pub(super) struct FailedAttempt<'a> {
    pub workflow: &'a ValidatedWorkflow,
    pub runtime: &'a SequentialRun<'a>,
    pub claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    pub git_record: Option<&'a noko_session::GitAttemptRecord>,
    /// The lineage that staged `git_record`.
    pub git_store: Option<&'a dyn noko_session::GitFinalizationStore>,
    pub git_disposition: Option<&'a noko_session::GitDisposition>,
    pub execution_id: &'a ExecutionId,
    pub index: usize,
    /// Whether the failure came from the step itself rather than host admission.
    pub from_step: bool,
    /// Capture context of the tracked fanout branch running this step.
    pub changes: Option<&'a super::change_tracking::BranchChanges>,
    /// Join step at which the local fanout branch running this step ends.
    pub stop_before: Option<&'a StepId>,
}

pub(super) fn settle(
    attempt: FailedAttempt<'_>,
    snapshot: &mut SessionSnapshot,
    before: &SessionSnapshot,
    error: StepFailure,
) -> Result<Settled, SequentialRunError> {
    let FailedAttempt {
        workflow,
        runtime,
        index,
        ..
    } = attempt;
    support::mark_failed(&mut snapshot.executions[index]);
    snapshot.executions[index].failure_kind = Some(error.kind.clone());
    snapshot.executions[index].completed_at = Some(runtime.clock.now());
    if error.kind == FailureKind::Stalled
        && let Some(restart) = error.rerun_restart
    {
        snapshot.executions[index].failure_reason = Some(format!(
            "stall_recovery:rerun:restart={restart}; attempt stalled; triggering rerun"
        ));
        snapshot.updated_at = runtime.clock.now();
        return persist(&attempt, snapshot, before, false);
    }
    snapshot.executions[index].failure_reason = Some(error.message.clone());
    snapshot.updated_at = runtime.clock.now();
    let step_id = snapshot.executions[index].step_id.clone();
    // Output rejection and cancellation are never advisory, as in Riela. A Git
    // attempt keeps its own disposition contract and stays fatal.
    let advisory = attempt.from_step
        && attempt.git_record.is_none()
        && !matches!(
            error.kind,
            FailureKind::Cancelled | FailureKind::InvalidOutput
        )
        && workflow.steps.iter().any(|step| {
            step.step.id == step_id
                && step_policy::failure_policy(&step.step) == StepFailurePolicy::Advisory
        });
    if advisory {
        // Riela captures after publishing an advisory failure; a rejected
        // capture fails the branch like it does after a successful node.
        let rejected = super::change_tracking::after_step(attempt.changes, &step_id).err();
        let next = crate::loop_guard::advisory_route(workflow, &step_id);
        let stalled = crate::loop_guard::on_advisory_failure(workflow, snapshot, index);
        if let Some(next) = &next {
            append_advisory_delivery(snapshot, index, next, runtime.clock.now())?;
        }
        snapshot.current_step_id.clone_from(&next);
        if stalled {
            snapshot.status = SessionStatus::Failed;
            snapshot.failure_kind = Some(FailureKind::LoopNotConverging);
        } else if next.is_none() {
            // Riela leaves a session without an unlabeled route unfinished.
            snapshot.status = SessionStatus::Failed;
            snapshot.failure_kind = Some(error.kind.clone());
        }
        if let Some(rejected) = &rejected {
            snapshot.executions[index].failure_reason = Some(rejected.to_string());
            snapshot.status = SessionStatus::Failed;
            snapshot.failure_kind = Some(super::change_tracking::failure_kind(rejected));
        }
        // A local branch ends at its join, also when its last node failed
        // advisorily: the join receives the empty advisory delivery and runs
        // only in the caller. Riela 1ef4e014 instead continues the branch into
        // the join, which would repeat the join's effects once per branch.
        if next.is_some() && attempt.stop_before == next.as_ref() && !snapshot.status.is_terminal()
        {
            snapshot.executions[index].set_completes_root_without_output(true);
            snapshot.status = SessionStatus::Completed;
        }
        let terminal = snapshot.status.is_terminal();
        let settled = persist(&attempt, snapshot, before, terminal)?;
        if terminal && matches!(settled, Settled::Continue) {
            support::notify_terminal(snapshot, runtime);
            return Ok(Settled::Returned(Box::new(snapshot.clone())));
        }
        return Ok(settled);
    }
    snapshot.status = SessionStatus::Failed;
    snapshot.failure_kind = Some(error.kind.clone());
    Ok(match persist(&attempt, snapshot, before, true)? {
        Settled::Continue => {
            support::notify_terminal(snapshot, runtime);
            Settled::Fatal(error)
        }
        other => other,
    })
}

fn persist(
    attempt: &FailedAttempt<'_>,
    snapshot: &mut SessionSnapshot,
    before: &SessionSnapshot,
    release: bool,
) -> Result<Settled, SequentialRunError> {
    let FailedAttempt {
        runtime,
        claim,
        git_record,
        git_store,
        git_disposition,
        execution_id,
        ..
    } = *attempt;
    if git_record.is_none()
        && let Some(claim) = claim
    {
        match claim.settle_claimed(before, snapshot, execution_id, false) {
            Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                return cancel_claimed_race(claim, before, execution_id, false, runtime)
                    .map(|snapshot| Settled::Returned(Box::new(snapshot)));
            }
            result => result?,
        }
        match claim.publish_claimed(snapshot, snapshot, execution_id, release, None) {
            Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                return cancel_claimed_race(claim, snapshot, execution_id, true, runtime)
                    .map(|snapshot| Settled::Returned(Box::new(snapshot)));
            }
            result => result?,
        }
    } else if let Some(record) = git_record {
        git_store
            .ok_or(noko_session::GitLineageError::Unsupported)?
            .settle_git_attempt(
                record,
                before,
                snapshot,
                git_disposition.unwrap_or(&noko_session::GitDisposition::StoppedUnknown),
            )?;
        if let Some(claim) = claim {
            claim.publish_claimed(snapshot, snapshot, execution_id, release, None)?;
        }
    } else {
        runtime.store.save(snapshot)?;
    }
    Ok(Settled::Continue)
}

/// Riela delivers an empty payload along the advisory route.
fn append_advisory_delivery(
    snapshot: &mut SessionSnapshot,
    index: usize,
    next: &StepId,
    created_at: chrono::DateTime<chrono::Utc>,
) -> Result<(), SequentialRunError> {
    let invalid = || SequentialRunError::Publication("invalid local message delivery".into());
    let execution = &snapshot.executions[index];
    let communication_id = CommunicationId::new(format!("local-route-{}", execution.execution_id))
        .map_err(|_| invalid())?;
    let created_order = snapshot
        .messages
        .iter()
        .map(|message| message.created_order)
        .max()
        .unwrap_or(0)
        .checked_add(1)
        .ok_or_else(invalid)?;
    snapshot.messages.push(WorkflowMessage {
        communication_id,
        from_step_id: execution.step_id.clone(),
        to_step_id: next.clone(),
        source_step_execution_id: execution.execution_id.clone(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: Value::Object(Default::default()),
        created_order,
        created_at,
        transition_condition: None,
    });
    Ok(())
}
