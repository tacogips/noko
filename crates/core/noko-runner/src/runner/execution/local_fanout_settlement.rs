//! Settle already-pinned local waves without replaying child work.
use super::*;
use noko_session::{LocalFanoutReceipt, LocalFanoutStatus};

#[allow(clippy::too_many_arguments)]
pub(super) async fn drive_pinned(
    runner: &WorkflowRunner,
    validated: &crate::preflight::ValidatedRun,
    history: Option<&(Value, Value)>,
    publisher: Option<&dyn noko_session::ReviewPublisher>,
    persistence: noko_session::ExecutionPersistence,
    publication: &StepPublication,
    snapshot: &mut SessionSnapshot,
    index: usize,
    claim: &dyn noko_session::ClaimedSessionStore,
    runtime: &SequentialRun<'_>,
) -> Result<bool, SequentialRunError> {
    let fanout = publication
        .fanout
        .as_ref()
        .ok_or(SequentialRunError::MissingStep)?;
    let group = fanout
        .declaration
        .group_id
        .as_deref()
        .ok_or_else(|| SequentialRunError::Publication("fanout group is absent".into()))?;
    let execution = snapshot.executions[index].execution_id.clone();
    let wave = match claim.load_local_fanout(snapshot, &execution, group) {
        Ok(wave) => wave,
        Err(StoreError::InvocationConflict) => {
            claim.recover_local_fanout(snapshot, &execution, group)?
        }
        Err(StoreError::NotFound) => return Ok(false),
        // Legacy stores may support only empty-wave publication.
        Err(StoreError::Backend(message)) if message == "claimed local fanout unsupported" => {
            return Ok(false);
        }
        Err(error) => return Err(error.into()),
    };
    if wave.branches.is_empty()
        || publication.route.next_step_id.as_ref() != Some(&wave.join)
        || fanout.target_step_id != wave.entry
    {
        return Err(SequentialRunError::Publication(
            "pinned local fanout destination mismatch".into(),
        ));
    }
    for branch in &wave.branches {
        if runtime.cancel.is_cancelled() {
            return Err(StoreError::CancellationPending.into());
        }
        claim.reserve_local_fanout(snapshot, &wave, &branch.reservation.key)?;
        let loaded = match runtime.store.load(&branch.reservation.child_session_id) {
            Ok(child) => Some(child),
            Err(StoreError::NotFound) => None,
            Err(error) => return Err(error.into()),
        };
        let child = if loaded
            .as_ref()
            .is_some_and(|child| child.status.is_terminal())
        {
            loaded.ok_or(SequentialRunError::AmbiguousAttempt)?
        } else {
            let initial = crate::runner::fanout::local_child_initial(snapshot, &wave, branch)?;
            let generation = uuid::Uuid::new_v4().to_string();
            let child = claim.admit_local_fanout_child(
                snapshot,
                &wave,
                &branch.reservation.key,
                &initial,
                &generation,
            )?;
            let child_claim = claim.bind_local_fanout_child(
                snapshot,
                &wave,
                &branch.reservation.key,
                &child,
                &generation,
            )?;
            let child_runtime = SequentialRun {
                store: runtime.store,
                clock: runtime.clock.clone(),
                driver: runtime.driver,
                observers: &[],
                cancel: runtime.cancel.child_token(),
                default_step_timeout_ms: runtime.default_step_timeout_ms,
            };
            Box::pin(runner.run_validated_snapshot(
                validated.clone(),
                child,
                &child_runtime,
                history.cloned(),
                RunCapabilities {
                    publisher,
                    claim: Some(&*child_claim),
                    boundary: None,
                    stop_before: Some(&wave.join),
                },
                persistence,
            ))
            .await?
        };
        if runtime.cancel.is_cancelled() {
            return Err(StoreError::CancellationPending.into());
        }
        // Only a completed boundary can be published until failure policy is pinned.
        if child.status != SessionStatus::Completed
            || child.current_step_id.as_ref() != Some(&wave.join)
        {
            return Err(SequentialRunError::Publication(
                "local branch is not settled at its join".into(),
            ));
        }
        let terminal = child
            .executions
            .last()
            .ok_or(SequentialRunError::AmbiguousAttempt)?;
        if terminal.status != ExecutionStatus::Completed
            || terminal.completes_root_without_output() != Some(true)
        {
            return Err(SequentialRunError::Publication(
                "local branch terminal is ambiguous".into(),
            ));
        }
        let output = child
            .messages
            .iter()
            .rev()
            .find(|message| message.to_step_id == wave.join)
            .map(|message| &message.payload)
            .or(terminal.accepted_output.as_ref())
            .cloned()
            .ok_or(SequentialRunError::AmbiguousAttempt)?;
        claim.settle_local_fanout(
            snapshot,
            &wave,
            &branch.reservation.key,
            &LocalFanoutReceipt {
                status: LocalFanoutStatus::Completed,
                output: Some(output),
            },
        )?;
    }
    if runtime.cancel.is_cancelled() {
        return Err(StoreError::CancellationPending.into());
    }
    let mut next = snapshot.clone();
    let source = &mut next.executions[index];
    source.status = ExecutionStatus::Completed;
    source.completed_at = Some(runtime.clock.now());
    if let Some(metadata) = source.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
    source.set_selected_transition_label(publication.route.transition_label.as_ref());
    next.current_step_id = Some(wave.join.clone());
    next.updated_at = runtime.clock.now();
    claim.publish_local_fanout(snapshot, &next, &wave)?;
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(true)
}
