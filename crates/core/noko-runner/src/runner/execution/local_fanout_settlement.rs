//! Settle already-pinned local waves without replaying child work.
use super::change_tracking::{BranchChanges, WaveTracking};
use super::fanout_publication::FanoutOutcome;
use super::*;
use crate::runner::fanout::change_evidence::reduce_failure_description;
use crate::runner::fanout::external::CalleeAdmissionError;
use crate::runner::fanout::policy::{self, BranchOutcome, JoinDecision};
use noko_session::{LocalFanoutReceipt, LocalFanoutStatus};
use noko_workflow::fanout::FanoutFailurePolicy;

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
    pre_resolved: Option<&crate::runner::fanout::external::ResolvedCallee>,
    inherited: Option<&BranchChanges>,
    stop_before: Option<&StepId>,
) -> Result<FanoutOutcome, SequentialRunError> {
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
        Err(StoreError::NotFound) => return Ok(FanoutOutcome::NotFanout),
        // Legacy stores may support only empty-wave publication.
        Err(StoreError::Backend(message)) if message == "claimed local fanout unsupported" => {
            return Ok(FanoutOutcome::NotFanout);
        }
        Err(error) => return Err(error.into()),
    };
    let mut digest_json = serde_json::json!({
        "declaration": fanout.declaration, "targetStepId": fanout.target_step_id,
        "joinStepId": publication.route.next_step_id
    });
    if let Some(id) = &fanout.external {
        digest_json["externalWorkflowId"] = serde_json::json!(id);
    }
    let digest = noko_session::dispatch_digest(&digest_json);
    let mut pinned_callee = None;
    let mut branches = Vec::with_capacity(wave.branches.len());
    for branch in &wave.branches {
        let version = branch.reservation.metadata.get("dispatchVersion");
        if version.is_none() || version.and_then(Value::as_u64) == Some(1) {
            return Err(SequentialRunError::Publication(
                "unsupported pre-v2 pinned local fanout dispatch".into(),
            ));
        }
        let dispatch =
            noko_session::LocalFanoutDispatch::from_metadata(&branch.reservation.metadata)?;
        let chain = crate::runner::fanout::external::external_nested::chain(snapshot)?;
        let depth = if dispatch.callee.is_some() {
            chain.len() + 1
        } else {
            chain.len().max(1)
        };
        let parent_digest =
            (depth > 1).then(|| noko_session::dispatch_digest(&serde_json::json!(chain)));
        if dispatch.depth as usize != depth
            || dispatch.parent_pin_digest != parent_digest
            || dispatch.callee.as_ref().map(|p| &p.workflow_id) != fanout.external.as_ref()
            || dispatch.declaration_digest != digest
            || dispatch.cross_workflow != fanout.cross_workflow
        {
            claim.fence_local_fanout(snapshot, &wave, "fanout_declaration_drift")?;
            return Err(SequentialRunError::Publication(
                "fanout declaration drift".into(),
            ));
        }
        if let Some(pin) = dispatch.callee {
            if pinned_callee
                .as_ref()
                .is_some_and(|existing| existing != &pin)
            {
                claim.fence_local_fanout(
                    snapshot,
                    &wave,
                    CalleeAdmissionError::Drift.recovery_reason(),
                )?;
                return Err(SequentialRunError::ExternalCalleeDrift);
            }
            pinned_callee = Some(pin);
        }
        branches.push(crate::runner::fanout::dependencies::PinnedBranch {
            index: branch.index,
            id: dispatch.branch_id,
            item: branch.item.clone(),
            depends_on: dispatch.depends_on,
            pre_completed_depends_on: dispatch.pre_completed_depends_on,
        });
    }
    if publication.route.next_step_id.as_ref() != Some(&wave.join)
        || fanout.target_step_id != wave.entry
    {
        return Err(SequentialRunError::Publication(
            "pinned local fanout destination mismatch".into(),
        ));
    }
    let resolved = if let Some(pin) = &pinned_callee {
        let Some(resolver) = runtime.driver.external_callees() else {
            return Err(SequentialRunError::Publication(
                "external callee resolver unavailable".into(),
            ));
        };
        if let Some(resolved) = pre_resolved {
            if &resolved.pin != pin {
                claim.fence_local_fanout(
                    snapshot,
                    &wave,
                    CalleeAdmissionError::Drift.recovery_reason(),
                )?;
                return Err(SequentialRunError::ExternalCalleeDrift);
            }
            None
        } else {
            match crate::runner::fanout::external::resolve_pinned(
                runner,
                resolver,
                pin,
                &snapshot.workflow_id,
                &snapshot.session_id,
                &fanout.declaration,
                fanout.cross_workflow,
                runtime.default_step_timeout_ms,
                runtime.driver.callee_launch_limits(),
            ) {
                Ok(resolved) => Some(resolved),
                Err(SequentialRunError::CalleeAdmission(reason)) => {
                    claim.fence_local_fanout(snapshot, &wave, reason.recovery_reason())?;
                    return Err(SequentialRunError::ExternalCalleeDrift);
                }
                Err(error) => return Err(error),
            }
        }
    } else {
        None
    };
    let resolved = pre_resolved.or(resolved.as_ref());
    claim.verify_local_fanout_wave(snapshot, &wave)?;
    if fanout.cross_workflow
        && let Some(child) = claim.unsettled_local_fanout_descendant(snapshot, &wave)?
    {
        return super::cross_workflow::fail_unsettled(
            publication,
            snapshot,
            index,
            claim,
            runtime,
            &wave,
            &child,
        );
    }
    let graph = crate::runner::fanout::dependencies::PinnedGraph {
        branches,
        completed_branch_ids_digest: None,
    };
    let policy = wave.failure_policy.unwrap_or(FanoutFailurePolicy::FailFast);
    let publication_failure = |failure: crate::runner::fanout::change_evidence::SnapshotFailure| {
        SequentialRunError::Publication(failure.to_string())
    };
    let tracking = WaveTracking::bind(
        runtime,
        &fanout.declaration,
        &snapshot.session_id,
        &execution,
        graph
            .branches
            .iter()
            .map(|branch| (branch.index, branch.id.as_str(), &branch.item)),
    )
    .map_err(publication_failure)?;
    // A cross-workflow callee stays inside its caller's tracked branch.
    let inherited = inherited.filter(|_| fanout.cross_workflow);
    let mut attempted = std::collections::BTreeSet::new();
    let mut observed_fail_fast = false;
    let outcomes = loop {
        let receipts = claim.read_local_fanout_receipts(snapshot, &wave)?;
        let mut by_id = std::collections::BTreeMap::new();
        for (key, receipt) in receipts {
            let pos = wave
                .branches
                .iter()
                .position(|b| b.reservation.key == key)
                .ok_or(SequentialRunError::AmbiguousAttempt)?;
            by_id.insert(graph.branches[pos].id.clone(), receipt);
        }
        let failed = by_id
            .values()
            .any(|r| r.status != LocalFanoutStatus::Completed);
        if policy == FanoutFailurePolicy::FailFast && failed && !observed_fail_fast {
            attempted.clear();
            observed_fail_fast = true;
        }
        let blocked = crate::runner::fanout::dependencies::blocked(policy, &graph, &by_id);
        let mut skipped = false;
        for id in blocked {
            let pos = graph
                .branches
                .iter()
                .position(|b| b.id == id)
                .ok_or(SequentialRunError::AmbiguousAttempt)?;
            let branch = &wave.branches[pos];
            match runtime.store.load(&branch.reservation.child_session_id) {
                Ok(_) => continue,
                Err(StoreError::NotFound) => {}
                Err(error) => return Err(error.into()),
            }
            let mut blocked_by: Vec<String> = graph.branches[pos]
                .depends_on
                .iter()
                .filter(|dep| {
                    by_id
                        .get(*dep)
                        .is_some_and(|r| r.status != LocalFanoutStatus::Completed)
                })
                .cloned()
                .collect();
            if blocked_by.is_empty() && policy == FanoutFailurePolicy::FailFast {
                blocked_by = by_id
                    .iter()
                    .filter(|(_, r)| r.status != LocalFanoutStatus::Completed)
                    .map(|(id, _)| id.clone())
                    .collect();
            }
            claim.skip_local_fanout_branch(
                snapshot,
                &wave,
                &branch.reservation.key,
                &LocalFanoutReceipt {
                    status: LocalFanoutStatus::Skipped,
                    output: None,
                    failure_kind: None,
                    blocked_by,
                },
            )?;
            skipped = true;
        }
        if skipped {
            continue;
        }
        let ready = crate::runner::fanout::dependencies::ready(&graph, &by_id);
        let mut selected = Vec::new();
        for (pos, branch) in wave.branches.iter().enumerate() {
            let id = &graph.branches[pos].id;
            if by_id.contains_key(id) || attempted.contains(id) {
                continue;
            }
            let resumable = match runtime.store.load(&branch.reservation.child_session_id) {
                Ok(child) => {
                    child.status == SessionStatus::Suspended
                        || child.status.is_terminal()
                        || (policy == FanoutFailurePolicy::FailFast && failed)
                }
                Err(StoreError::NotFound) => false,
                Err(error) => return Err(error.into()),
            };
            if (ready.contains(id) && !(policy == FanoutFailurePolicy::FailFast && failed))
                || resumable
            {
                attempted.insert(id.clone());
                selected.push(branch);
            }
        }
        if selected.is_empty() {
            break graph
                .branches
                .iter()
                .map(|branch| {
                    let receipt = by_id.get(&branch.id);
                    BranchOutcome {
                        index: branch.index,
                        status: match receipt.map(|r| r.status) {
                            Some(LocalFanoutStatus::Completed) => SessionStatus::Completed,
                            Some(LocalFanoutStatus::Failed) => SessionStatus::Failed,
                            Some(LocalFanoutStatus::Cancelled | LocalFanoutStatus::Skipped) => {
                                SessionStatus::Cancelled
                            }
                            None => SessionStatus::Suspended,
                        },
                        failure_kind: receipt.and_then(|r| r.failure_kind.clone()),
                        output: receipt.and_then(|r| r.output.clone()),
                    }
                })
                .collect::<Vec<_>>();
        }
        super::local_fanout_rounds::run_round(
            runner,
            validated,
            history,
            publisher,
            persistence,
            snapshot,
            claim,
            runtime,
            resolved.map_or(
                super::local_fanout_rounds::BranchRuntime::Local,
                super::local_fanout_rounds::BranchRuntime::External,
            ),
            &wave,
            selected,
            policy,
            failed,
            tracking.as_ref(),
            inherited,
        )
        .await?;
        // Allow cancellation to be observed after the durable round before admitting more children.
        tokio::task::yield_now().await;
        if runtime.cancel.is_cancelled() {
            return Err(StoreError::CancellationPending.into());
        }
    };
    let decision = policy::settle(policy, &outcomes);
    if matches!(decision, JoinDecision::Pending) {
        claim.hold_local_fanout(snapshot, &wave)?;
        return Ok(FanoutOutcome::Held);
    }
    if runtime.cancel.is_cancelled() {
        return Err(StoreError::CancellationPending.into());
    }
    let evidence = tracking
        .as_ref()
        .map(WaveTracking::reduce)
        .transpose()
        .map_err(publication_failure)?;
    let branches_failed = matches!(decision, JoinDecision::Failed { .. });
    let reduction = evidence
        .as_ref()
        .and_then(reduce_failure_description)
        .filter(|_| policy != FanoutFailurePolicy::CollectPartial);
    let mut next = snapshot.clone();
    let source = &mut next.executions[index];
    let failed = branches_failed || reduction.is_some();
    if !branches_failed && let Some(reason) = reduction {
        source.failure_reason = Some(format!(
            "fanout '{group}' dispatch failed: fanout change evidence reduction failed: {reason}"
        ));
    }
    // Riela accepts the caller output before it dispatches a cross-workflow call,
    // so a failed callee fails the session and leaves the source step completed.
    let step_failed = failed && !fanout.cross_workflow;
    source.status = if step_failed {
        ExecutionStatus::Failed
    } else {
        ExecutionStatus::Completed
    };
    source.failure_kind = step_failed.then_some(FailureKind::FanoutDispatchFailed);
    source.completed_at = Some(runtime.clock.now());
    if let Some(metadata) = source.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
    source.set_selected_transition_label(publication.route.transition_label.as_ref());
    if failed {
        next.status = SessionStatus::Failed;
        next.failure_kind = Some(FailureKind::FanoutDispatchFailed);
    } else {
        next.current_step_id = Some(wave.join.clone());
    }
    // A call resuming at the join of its own local branch ends that branch.
    let ends_branch = !failed && fanout.cross_workflow && stop_before == Some(&wave.join);
    if ends_branch {
        next.executions[index].set_completes_root_without_output(true);
        next.status = SessionStatus::Completed;
    }
    next.updated_at = runtime.clock.now();
    if failed && fanout.cross_workflow {
        next.executions[index].failure_reason =
            Some(super::cross_workflow::callee_failure(&wave, runtime)?);
    }
    match (&evidence, publication.accepted_review.as_ref()) {
        (Some(evidence), None) => {
            claim.publish_local_fanout_with_evidence(snapshot, &next, &wave, evidence)?;
        }
        (None, Some(receipt)) => {
            claim.publish_reviewed_local_fanout(snapshot, &next, &wave, receipt)?;
        }
        (None, None) => claim.publish_local_fanout(snapshot, &next, &wave)?,
        (Some(_), Some(_)) => {
            return Err(SequentialRunError::Publication(
                "unsupported fanout route".into(),
            ));
        }
    }
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(if ends_branch {
        FanoutOutcome::Terminal
    } else {
        FanoutOutcome::Advanced
    })
}
