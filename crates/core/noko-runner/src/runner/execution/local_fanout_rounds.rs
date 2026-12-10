//! Drive a single dependency round of local children.
use super::change_tracking::{BranchChanges, WaveTracking};
use super::*;
use crate::runner::fanout::policy::{self, BranchDisposition, BranchOutcome};
use noko_session::{LocalFanoutBranch, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave};
use noko_workflow::fanout::FanoutFailurePolicy;

#[derive(Clone, Copy)]
pub(super) enum BranchRuntime<'a> {
    Local,
    External(&'a crate::runner::fanout::external::ResolvedCallee),
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run_round(
    runner: &WorkflowRunner,
    validated: &crate::preflight::ValidatedRun,
    history: Option<&(Value, Value)>,
    publisher: Option<&dyn noko_session::ReviewPublisher>,
    persistence: noko_session::ExecutionPersistence,
    snapshot: &SessionSnapshot,
    claim: &dyn noko_session::ClaimedSessionStore,
    runtime: &SequentialRun<'_>,
    branch_runtime: BranchRuntime<'_>,
    wave: &LocalFanoutWave,
    selected: Vec<&LocalFanoutBranch>,
    policy: FanoutFailurePolicy,
    already_failed: bool,
    tracking: Option<&WaveTracking>,
    inherited: Option<&BranchChanges>,
) -> Result<(), SequentialRunError> {
    let mut prepared = Vec::with_capacity(wave.branches.len());
    for branch in selected {
        if runtime.cancel.is_cancelled() {
            return Err(StoreError::CancellationPending.into());
        }
        claim.reserve_local_fanout(snapshot, wave, &branch.reservation.key)?;
        let loaded = match runtime.store.load(&branch.reservation.child_session_id) {
            Ok(child) => Some(child),
            Err(StoreError::NotFound) => None,
            Err(error) => return Err(error.into()),
        };
        let initial = crate::runner::fanout::local_child_initial(snapshot, wave, branch)?;
        if let Some(child) = &loaded {
            for field in ["externalRootWorkflowId", "externalPinChain"] {
                if child.metadata.get(field) != initial.metadata.get(field) {
                    return Err(StoreError::InvocationConflict.into());
                }
            }
        }
        if loaded
            .as_ref()
            .is_some_and(|child| child.status.is_terminal())
        {
            prepared.push((
                branch,
                loaded.ok_or(SequentialRunError::AmbiguousAttempt)?,
                None,
            ));
            continue;
        }
        // Initially ready branches were captured before the wave was pinned.
        if loaded.is_none()
            && noko_session::LocalFanoutDispatch::from_metadata(&branch.reservation.metadata)
                .is_ok_and(|dispatch| !dispatch.depends_on.is_empty())
            && let Some(changes) = tracking.and_then(|tracking| tracking.branch(branch.index))
        {
            changes.baseline();
        }
        let generation = uuid::Uuid::new_v4().to_string();
        let child = claim.admit_local_fanout_child(
            snapshot,
            wave,
            &branch.reservation.key,
            &initial,
            &generation,
        )?;
        let child_claim = claim.bind_local_fanout_child(
            snapshot,
            wave,
            &branch.reservation.key,
            &child,
            &generation,
        )?;
        prepared.push((branch, child, Some(child_claim)));
    }
    let cancel_siblings = runtime.cancel.child_token();
    if policy == FanoutFailurePolicy::FailFast
        && (already_failed
            || prepared.iter().any(|(_, child, _)| {
                child.status == SessionStatus::Cancelled
                    || (child.status == SessionStatus::Failed
                        && child.failure_kind != Some(FailureKind::MaxStepsExceeded))
            }))
    {
        cancel_siblings.cancel();
    }
    let tasks = prepared
        .into_iter()
        .map(|(branch, child, child_claim)| {
            let cancel = cancel_siblings.child_token();
            let join = &wave.join;
            let changes = tracking
                .and_then(|tracking| tracking.branch(branch.index))
                .or(inherited);
            let (child_validated, child_driver, child_history, child_publisher, stop_before) =
                match branch_runtime {
                    BranchRuntime::Local => {
                        (validated, runtime.driver, history, publisher, Some(join))
                    }
                    // Callee review gates cannot use the parent's review publisher.
                    BranchRuntime::External(callee) => (
                        &callee.run,
                        &*callee.driver,
                        Some(&callee.history),
                        None,
                        None,
                    ),
                };
            let task: std::pin::Pin<
                Box<dyn std::future::Future<Output = Result<_, SequentialRunError>> + Send + '_>,
            > = Box::pin(async move {
                let child = if let Some(child_claim) = child_claim {
                    let inherited = runtime.driver.external_callees().map(|resolver| {
                        crate::runner::fanout::external::BorrowedExternalCallees {
                            inner: child_driver,
                            resolver,
                            limits: runtime.driver.callee_launch_limits(),
                        }
                    });
                    let child_driver: &dyn StepExecutionDriver =
                        inherited.as_ref().map_or(child_driver, |driver| driver);
                    let child_runtime = SequentialRun {
                        store: runtime.store,
                        clock: runtime.clock.clone(),
                        driver: child_driver,
                        observers: runtime.observers,
                        cancel,
                        default_step_timeout_ms: runtime.default_step_timeout_ms,
                    };
                    let child_id = child.session_id.clone();
                    let result = Box::pin(runner.run_validated_snapshot(
                        child_validated.clone(),
                        child,
                        &child_runtime,
                        child_history.cloned(),
                        RunCapabilities {
                            publisher: child_publisher,
                            claim: Some(&*child_claim),
                            boundary: None,
                            stop_before,
                            changes,
                        },
                        persistence,
                    ))
                    .await;
                    match result {
                        Ok(child) => child,
                        Err(SequentialRunError::Step(_)) => runtime.store.load(&child_id)?,
                        Err(error) => return Err(error),
                    }
                } else {
                    child
                };
                Ok((branch, child))
            });
            task
        })
        .collect();
    let limit = wave.concurrency.max(1);
    let completed =
        crate::runner::fanout::concurrent::execute(tasks, limit, policy, &cancel_siblings).await?;

    for (branch, child) in completed {
        if runtime.cancel.is_cancelled() {
            return Err(StoreError::CancellationPending.into());
        }
        let mut outcome = BranchOutcome {
            index: branch.index,
            status: child.status,
            failure_kind: child.failure_kind.clone(),
            output: None,
        };
        let status = match policy::classify(&outcome) {
            BranchDisposition::Completed => {
                if matches!(branch_runtime, BranchRuntime::Local)
                    && child.current_step_id.as_ref() != Some(&wave.join)
                {
                    return Err(SequentialRunError::Publication(
                        "local branch did not reach its join".into(),
                    ));
                }
                let terminal = child
                    .executions
                    .last()
                    .ok_or(SequentialRunError::AmbiguousAttempt)?;
                // A branch may also end at its join on an advisory failure.
                let advisory_failure = matches!(branch_runtime, BranchRuntime::Local)
                    && terminal.status == ExecutionStatus::Failed
                    && terminal.completes_root_without_output() == Some(true);
                if terminal.status != ExecutionStatus::Completed && !advisory_failure {
                    return Err(SequentialRunError::Publication(
                        "local branch terminal is ambiguous".into(),
                    ));
                }
                outcome.output = Some(if matches!(branch_runtime, BranchRuntime::External(_)) {
                    terminal
                        .accepted_output
                        .clone()
                        .ok_or(SequentialRunError::AmbiguousAttempt)?
                } else {
                    child
                        .messages
                        .iter()
                        .rev()
                        .find(|message| message.to_step_id == wave.join)
                        .map(|message| &message.payload)
                        .or(terminal.accepted_output.as_ref())
                        .cloned()
                        .ok_or(SequentialRunError::AmbiguousAttempt)?
                });
                LocalFanoutStatus::Completed
            }
            BranchDisposition::Failed => {
                if policy == FanoutFailurePolicy::FailFast {
                    cancel_siblings.cancel();
                }
                if child.status == SessionStatus::Cancelled {
                    LocalFanoutStatus::Cancelled
                } else {
                    LocalFanoutStatus::Failed
                }
            }
            BranchDisposition::Pending | BranchDisposition::Resumable => {
                continue;
            }
        };
        claim.settle_local_fanout(
            snapshot,
            wave,
            &branch.reservation.key,
            &LocalFanoutReceipt {
                status,
                output: outcome.output.clone(),
                failure_kind: outcome.failure_kind.clone(),
                blocked_by: Vec::new(),
            },
        )?;
    }
    Ok(())
}
