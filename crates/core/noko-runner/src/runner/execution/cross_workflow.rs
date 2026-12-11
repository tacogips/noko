//! Riela cross-workflow transitions (`toWorkflowId` plus `resumeStepId`).
//!
//! A call is a pinned wave with exactly one external callee, so the caller claim,
//! the child session, drift fencing and replay are those of external fanout. The
//! callee takes the handoff output as its variables, and its root output is
//! delivered to the caller resume step.
use super::fanout_publication::FanoutOutcome;
use super::*;
use crate::runner::fanout::{FanoutWave, PlannedBranch, external, external::external_nested};
use noko_session::{CROSS_WORKFLOW_GROUP, LocalFanoutWave, MAX_CROSS_WORKFLOW_DEPTH};

#[allow(clippy::too_many_arguments)]
pub(super) async fn publish(
    runner: &WorkflowRunner,
    validated: &crate::preflight::ValidatedRun,
    history: Option<&(Value, Value)>,
    publisher: Option<&dyn noko_session::ReviewPublisher>,
    stop_before: Option<&StepId>,
    persistence: noko_session::ExecutionPersistence,
    publication: &StepPublication,
    snapshot: &mut SessionSnapshot,
    index: usize,
    claim: &dyn noko_session::ClaimedSessionStore,
    runtime: &SequentialRun<'_>,
    changes: Option<&super::change_tracking::BranchChanges>,
) -> Result<FanoutOutcome, SequentialRunError> {
    // A pinned call is replayed from its journal, never resolved afresh.
    let replayed = super::local_fanout_settlement::drive_pinned(
        runner,
        validated,
        history,
        publisher,
        persistence,
        publication,
        snapshot,
        index,
        claim,
        runtime,
        None,
        changes,
        stop_before,
    )
    .await?;
    if replayed != FanoutOutcome::NotFanout {
        return Ok(replayed);
    }
    let fanout = publication
        .fanout
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    let workflow = fanout
        .external
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    let refused =
        |reason: &str| format!("cross-workflow dispatch to '{workflow}' failed: {reason}");
    let receipt = publication.accepted_review.as_ref();
    if external_nested::chain(snapshot)?.len() >= MAX_CROSS_WORKFLOW_DEPTH as usize {
        let reason = format!(
            "cross-workflow dispatch depth exceeded {MAX_CROSS_WORKFLOW_DEPTH}; \
             check workflows for a call cycle"
        );
        return refuse(snapshot, index, claim, runtime, refused(&reason), receipt);
    }
    let Some(resolver) = runtime.driver.external_callees() else {
        return refuse(
            snapshot,
            index,
            claim,
            runtime,
            refused("no callee workflow resolver is available"),
            receipt,
        );
    };
    let resolved = match external::admit_callee(
        runner,
        resolver,
        &snapshot.workflow_id,
        Some(&snapshot.session_id),
        &fanout.declaration,
        true,
        workflow,
        &fanout.target_step_id,
        runtime.default_step_timeout_ms,
        runtime.driver.callee_launch_limits(),
    ) {
        Ok(resolved) => resolved,
        Err(SequentialRunError::Step(failure)) => {
            let reason = refused(&failure.message);
            return refuse(snapshot, index, claim, runtime, reason, receipt);
        }
        Err(error) => return Err(error),
    };
    let execution = &snapshot.executions[index];
    let input = execution
        .accepted_output
        .as_ref()
        .ok_or(SequentialRunError::AmbiguousAttempt)?;
    if !input.is_object() {
        return refuse(
            snapshot,
            index,
            claim,
            runtime,
            refused("the handoff output is not an object"),
            receipt,
        );
    }
    let resume = publication
        .route
        .next_step_id
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    let call = FanoutWave {
        group_id: CROSS_WORKFLOW_GROUP.into(),
        branches: vec![PlannedBranch {
            index: 0,
            id: "callee".into(),
            item: Value::Null,
            depends_on: Vec::new(),
            pre_completed_depends_on: Vec::new(),
        }],
        context: None,
        concurrency: 1,
        completed_branch_ids_digest: None,
    };
    let mut wave = crate::runner::fanout::local_journal_wave(
        &call,
        &snapshot.session_id,
        &execution.execution_id,
        resume,
        &fanout.target_step_id,
        input,
    )?;
    crate::runner::fanout::step_outputs::configure_cross_wave(
        &mut wave,
        &fanout.declaration,
        snapshot,
        &resolved.pin,
    )
    .map_err(|error| SequentialRunError::Publication(error.to_string()))?;
    claim.pin_local_fanout(snapshot, &wave)?;
    super::local_fanout_settlement::drive_pinned(
        runner,
        validated,
        history,
        publisher,
        persistence,
        publication,
        snapshot,
        index,
        claim,
        runtime,
        Some(&resolved),
        changes,
        stop_before,
    )
    .await
}

/// Fail the caller for a call that cannot start; no callee session exists.
pub(super) fn refuse(
    snapshot: &mut SessionSnapshot,
    index: usize,
    claim: &dyn noko_session::ClaimedSessionStore,
    runtime: &SequentialRun<'_>,
    reason: String,
    receipt: Option<&noko_session::AcceptedReviewReceipt>,
) -> Result<FanoutOutcome, SequentialRunError> {
    let mut next = snapshot.clone();
    let source = &mut next.executions[index];
    source.status = ExecutionStatus::Completed;
    source.completed_at = Some(runtime.clock.now());
    source.failure_reason = Some(reason);
    if let Some(metadata) = source.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
    let execution = source.execution_id.clone();
    next.status = SessionStatus::Failed;
    next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
    next.updated_at = runtime.clock.now();
    // A call reclaimed from a staged output holds only a reserved claim.
    claim.resume_staged_publication(snapshot, &execution)?;
    claim.publish_claimed(snapshot, &next, &execution, false, receipt)?;
    // The store may add recovery lineage as the terminal state is read back;
    // the run loop then exits on the failure and releases the claim.
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(FanoutOutcome::Advanced)
}

/// Settle a call whose callee has an attempt of unknown effect: nothing is run
/// again, the wave records a dedicated recovery reason and the session fails.
#[allow(clippy::too_many_arguments)]
pub(super) fn fail_unsettled(
    publication: &StepPublication,
    snapshot: &mut SessionSnapshot,
    index: usize,
    claim: &dyn noko_session::ClaimedSessionStore,
    runtime: &SequentialRun<'_>,
    wave: &LocalFanoutWave,
    child: &SessionId,
) -> Result<FanoutOutcome, SequentialRunError> {
    let workflow = publication
        .fanout
        .as_ref()
        .and_then(|fanout| fanout.external.as_ref())
        .ok_or(SequentialRunError::MissingStep)?;
    let mut next = snapshot.clone();
    let source = &mut next.executions[index];
    source.status = ExecutionStatus::Completed;
    source.completed_at = Some(runtime.clock.now());
    source.failure_reason = Some(format!(
        "cross-workflow dispatch to '{workflow}' failed: nested child '{child}' has an \
         unresolved in-flight effect"
    ));
    if let Some(metadata) = source.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
    source.set_selected_transition_label(publication.route.transition_label.as_ref());
    next.status = SessionStatus::Failed;
    next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
    next.updated_at = runtime.clock.now();
    claim.fail_unsettled_local_fanout(
        snapshot,
        &next,
        wave,
        noko_session::UNSETTLED_CALLEE_RECOVERY_REASON,
        publication.accepted_review.as_ref(),
    )?;
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(FanoutOutcome::Advanced)
}

/// Name the failed callee session and its own reason on the caller execution.
pub(super) fn callee_failure(
    wave: &LocalFanoutWave,
    runtime: &SequentialRun<'_>,
) -> Result<String, SequentialRunError> {
    let branch = wave
        .branches
        .first()
        .ok_or(SequentialRunError::AmbiguousAttempt)?;
    let child = runtime.store.load(&branch.reservation.child_session_id)?;
    let status = match child.status {
        SessionStatus::Cancelled => "cancelled",
        _ => "failed",
    };
    let cause = child
        .executions
        .iter()
        .rev()
        .find_map(|execution| execution.failure_reason.as_deref())
        .map_or_else(String::new, |reason| format!(": {reason}"));
    Ok(format!(
        "cross-workflow dispatch to '{}' failed: callee session '{}' ended with status '{status}'{cause}",
        child.workflow_id, child.session_id
    ))
}
