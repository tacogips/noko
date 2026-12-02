//! Settle already-pinned local waves without replaying child work.
use super::fanout_publication::FanoutOutcome;
use super::*;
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
        if dispatch.callee.as_ref().map(|p| &p.workflow_id) != fanout.external.as_ref()
            || dispatch.declaration_digest != digest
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
                runtime.default_step_timeout_ms,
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
    let graph = crate::runner::fanout::dependencies::PinnedGraph {
        branches,
        completed_branch_ids_digest: None,
    };
    let policy = wave.failure_policy.unwrap_or(FanoutFailurePolicy::FailFast);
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
    let mut next = snapshot.clone();
    let source = &mut next.executions[index];
    let failed = matches!(decision, JoinDecision::Failed { .. });
    source.status = if failed {
        ExecutionStatus::Failed
    } else {
        ExecutionStatus::Completed
    };
    source.failure_kind = failed.then_some(FailureKind::FanoutDispatchFailed);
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
    next.updated_at = runtime.clock.now();
    claim.publish_local_fanout(snapshot, &next, &wave)?;
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(FanoutOutcome::Advanced)
}
