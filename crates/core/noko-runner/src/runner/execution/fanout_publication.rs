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
    pub external: Option<noko_workflow::model::WorkflowId>,
    /// Trusted publisher verified admission for concurrency above one.
    pub read_only: bool,
    /// A `toWorkflowId` transition: one callee whose output maps back to the
    /// route destination.
    pub cross_workflow: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum FanoutOutcome {
    NotFanout,
    Advanced,
    Held,
    /// The session is terminal and that state is already published.
    Terminal,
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
    changes: Option<&super::change_tracking::BranchChanges>,
) -> Result<FanoutOutcome, SequentialRunError> {
    let Some(fanout) = &publication.fanout else {
        return Ok(FanoutOutcome::NotFanout);
    };
    // A cross-workflow call is one durable invocation, so it may start from a
    // local branch step or an accepted review gate; a fanout may not.
    if fanout.cross_workflow {
        let claim = claim.ok_or_else(|| {
            SequentialRunError::Publication(
                "cross-workflow dispatch requires a durable claim".into(),
            )
        })?;
        return super::cross_workflow::publish(
            runner,
            validated,
            history,
            publisher,
            stop_before,
            persistence,
            publication,
            snapshot,
            index,
            claim,
            runtime,
            changes,
        )
        .await;
    }
    if stop_before.is_some() {
        return Err(SequentialRunError::Publication(
            "nested local fanout unsupported".into(),
        ));
    }
    if publication.accepted_review.is_some() {
        return Err(SequentialRunError::Publication(
            "unsupported fanout route".into(),
        ));
    }
    if fanout.external.is_none()
        && let Some(reason) = crate::runner::fanout_support::unsupported_local_fanout(
            &fanout.declaration,
            fanout.read_only,
        )
    {
        return Err(SequentialRunError::Publication(reason.into()));
    }
    let claim = claim
        .ok_or_else(|| SequentialRunError::Publication("fanout requires a durable claim".into()))?;
    let outcome = super::local_fanout_settlement::drive_pinned(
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
        None,
    )
    .await?;
    if outcome != FanoutOutcome::NotFanout {
        return Ok(outcome);
    }
    let resolved = if let Some(id) = &fanout.external {
        crate::runner::fanout::external::external_nested::check_snapshot(snapshot, id)?;
        let resolver = runtime.driver.external_callees().ok_or_else(|| {
            SequentialRunError::Publication("external_callee_resolver_unavailable".into())
        })?;
        Some(crate::runner::fanout::external::admit_callee(
            runner,
            resolver,
            &snapshot.workflow_id,
            Some(&snapshot.session_id),
            &fanout.declaration,
            false,
            id,
            &fanout.target_step_id,
            runtime.default_step_timeout_ms,
            runtime.driver.callee_launch_limits(),
        )?)
    } else {
        None
    };
    let execution = &snapshot.executions[index];
    let input = execution
        .accepted_output
        .as_ref()
        .ok_or(SequentialRunError::AmbiguousAttempt)?;
    let wave = crate::runner::fanout::plan_local_wave(
        &fanout.declaration,
        input,
        effective_fanout_limit(
            &validated.workflow.definition,
            runtime.driver.max_fanout_concurrency(),
        ),
    )
    .map_err(|error| SequentialRunError::Publication(error.to_string()))?;
    let join = publication
        .route
        .next_step_id
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    if !wave.branches.is_empty()
        || fanout.declaration.failure_policy
            == Some(noko_workflow::fanout::FanoutFailurePolicy::CollectPartial)
    {
        let mut local = crate::runner::fanout::local_journal_wave(
            &wave,
            &snapshot.session_id,
            &execution.execution_id,
            join,
            &fanout.target_step_id,
            input,
        )?;
        local.failure_policy = fanout.declaration.failure_policy;
        crate::runner::fanout::step_outputs::configure_local_wave(
            &mut local,
            &fanout.declaration,
            snapshot,
            resolved.as_ref().map(|r| &r.pin),
        )
        .map_err(|error| SequentialRunError::Publication(error.to_string()))?;
        let execution = execution.execution_id.clone();
        if let Err(failure) = super::change_tracking::preflight(
            runtime,
            &fanout.declaration,
            &snapshot.session_id,
            &execution,
            &wave,
        ) {
            let reason = format!(
                "fanout '{}' dispatch failed: fanout dispatch preflight failed: {failure}",
                wave.group_id
            );
            return super::cross_workflow::refuse(snapshot, index, claim, runtime, reason, None);
        }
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
            resolved.as_ref(),
            changes,
            None,
        )
        .await;
    }
    claim.prepare_empty_fanout(
        snapshot,
        &execution.execution_id,
        &wave.group_id,
        join,
        &wave.context.unwrap_or(Value::Null),
        fanout
            .declaration
            .write_ownership
            .as_ref()
            .is_some_and(|ownership| {
                ownership.mode == noko_workflow::fanout::FanoutWriteOwnershipMode::SharedWorkspace
            }),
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
    Ok(FanoutOutcome::Advanced)
}

fn effective_fanout_limit(
    definition: &noko_workflow::model::WorkflowDefinition,
    host_limit: usize,
) -> usize {
    let configured = definition
        .authored()
        .defaults
        .attributes
        .get("fanoutConcurrency")
        .and_then(Value::as_u64)
        .and_then(|value| usize::try_from(value).ok())
        .filter(|value| *value > 0);
    configured.unwrap_or(host_limit).min(host_limit).max(1)
}

#[cfg(test)]
mod limit_tests {
    use super::*;

    #[test]
    fn workflow_limit_is_bounded_by_host_limit() {
        let source = serde_json::from_value(
            serde_json::json!({"id":"w", "defaults":{"fanoutConcurrency":3}}),
        )
        .unwrap();
        let definition = noko_workflow::model::WorkflowDefinition::materialize(source).unwrap();
        assert_eq!(effective_fanout_limit(&definition, 16), 3);
        assert_eq!(effective_fanout_limit(&definition, 2), 2);
    }
}
