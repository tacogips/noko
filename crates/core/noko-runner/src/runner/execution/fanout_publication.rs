//! Claim-fenced empty-wave publication.
use super::*;

/// Selected route reported by the trusted output publisher.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PublishedStepRoute {
    pub next_step_id: Option<StepId>,
    pub transition_label: Option<TransitionLabel>,
}

/// A committed route and the runner-owned local delivery it authorizes.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct StepPublication {
    pub route: PublishedStepRoute,
    pub deliver_accepted_output: bool,
    /// Present only when a trusted publisher accepted a declared review gate.
    pub accepted_review: Option<noko_session::AcceptedReviewReceipt>,
    pub fanout: Option<FanoutPublication>,
}

/// Authored fanout selected by the trusted route publisher.
#[derive(Debug, Clone, PartialEq)]
pub struct FanoutPublication {
    pub declaration: noko_workflow::fanout::FanoutDeclaration,
    /// Validated entry step for local branches.
    pub target_step_id: StepId,
    pub external: bool,
}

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
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
    runtime: &SequentialRun<'_>,
) -> Result<bool, SequentialRunError> {
    let Some(fanout) = &publication.fanout else {
        return Ok(false);
    };
    if stop_before.is_some() {
        return Err(SequentialRunError::Publication(
            "nested local fanout unsupported".into(),
        ));
    }
    if publication.accepted_review.is_some()
        || crate::runner::fanout_support::unsupported_local_fanout(
            &fanout.declaration,
            fanout.external,
        )
        .is_some()
    {
        return Err(SequentialRunError::Publication(
            "unsupported fanout route".into(),
        ));
    }
    let claim = claim
        .ok_or_else(|| SequentialRunError::Publication("fanout requires a durable claim".into()))?;
    if super::local_fanout_settlement::drive_pinned(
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
    )
    .await?
    {
        return Ok(true);
    }
    let execution = &snapshot.executions[index];
    let input = execution
        .accepted_output
        .as_ref()
        .ok_or(SequentialRunError::AmbiguousAttempt)?;
    let wave = crate::runner::fanout::plan_wave(&fanout.declaration, input, 1)
        .map_err(|error| SequentialRunError::Publication(error.to_string()))?;
    let join = publication
        .route
        .next_step_id
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    if !wave.branches.is_empty() {
        let local = crate::runner::fanout::local_journal_wave(
            &wave,
            &snapshot.session_id,
            &execution.execution_id,
            join,
            &fanout.target_step_id,
            input,
        )?;
        claim.pin_local_fanout(snapshot, &local)?;
        return super::local_fanout_settlement::drive_pinned(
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
        )
        .await;
    }
    claim.prepare_empty_fanout(
        snapshot,
        &execution.execution_id,
        &wave.group_id,
        join,
        &wave.context.unwrap_or(Value::Null),
    )?;
    if runtime.cancel.is_cancelled() {
        return Err(SequentialRunError::Store(StoreError::CancellationPending));
    }
    let mut next = snapshot.clone();
    let execution = &mut next.executions[index];
    execution.status = ExecutionStatus::Completed;
    execution.completed_at = Some(runtime.clock.now());
    if let Some(metadata) = execution.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
    execution.set_selected_transition_label(publication.route.transition_label.as_ref());
    next.current_step_id = Some(join.clone());
    next.updated_at = runtime.clock.now();
    let execution_id = execution.execution_id.clone();
    claim.settle_fanout(snapshot, &next, &execution_id, &wave.group_id)?;
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(true)
}
