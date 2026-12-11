use super::*;

/// Tells the driver, when the run loop of a session ends in any way, to drop
/// what it kept in memory for the run.
pub(super) struct RunScope<'a> {
    driver: &'a dyn StepExecutionDriver,
    session: SessionId,
}

pub(super) fn run_scope<'a>(
    driver: &'a dyn StepExecutionDriver,
    session: &SessionId,
) -> RunScope<'a> {
    RunScope {
        driver,
        session: session.clone(),
    }
}

impl Drop for RunScope<'_> {
    fn drop(&mut self) {
        self.driver.end_session_run(&self.session);
    }
}

/// Preserve a running snapshot byte-for-byte so its pinned wave remains authoritative.
pub(super) fn start_running(
    snapshot: &mut SessionSnapshot,
    runtime: &SequentialRun<'_>,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
) -> Result<Option<SessionSnapshot>, SequentialRunError> {
    if snapshot.status == SessionStatus::Running {
        return Ok(None);
    }
    let previous = snapshot.clone();
    snapshot.status = SessionStatus::Running;
    snapshot.updated_at = runtime.clock.now();
    if let Some(claim) = claim {
        match claim.save_claimed(&previous, snapshot) {
            Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                let mut cancelled = previous.clone();
                cancelled.status = SessionStatus::Cancelled;
                cancelled.failure_kind = Some(FailureKind::Cancelled);
                cancelled.updated_at = runtime.clock.now();
                claim.release_claimed(&previous, &cancelled)?;
                for observer in runtime.observers {
                    observer.on_end(&RunEvent::SessionCancelled);
                }
                return Ok(Some(cancelled));
            }
            result => result?,
        }
    } else {
        runtime.store.save(snapshot)?;
    }
    Ok(None)
}

/// Reject timeout-bearing routes without a verified cancellation contract before execution.
pub fn validate_timeout_routes(
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: Option<&Value>,
    default_ms: Option<u64>,
    driver: &dyn StepExecutionDriver,
) -> Result<(), SequentialRunError> {
    for step in &workflow.steps {
        if effective_step_timeout(step, workflow, default_ms, payloads).is_some()
            && !driver.supports_workflow_step_timeout(workflow, step)
        {
            return Err(SequentialRunError::Step(StepFailure {
                kind: FailureKind::PolicyBlocked,
                message: "step timeout requires a verified cancellation contract".into(),
                rerun_restart: None,
                teardown: None,
            }));
        }
    }
    Ok(())
}

pub(super) fn effective_step_timeout(
    step: &ValidatedStep,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    default_ms: Option<u64>,
    payloads: Option<&Value>,
) -> Option<u64> {
    let authored = workflow.definition.authored();
    let node = authored
        .nodes
        .iter()
        .chain(&authored.node_registry)
        .find(|node| node.id == step.step.node_id);
    step.step
        .attributes
        .get("timeoutMs")
        .and_then(Value::as_u64)
        .or_else(|| {
            node.and_then(|node| serde_json::to_value(node).ok())
                .and_then(|node| node.get("timeoutMs").and_then(Value::as_u64))
        })
        .or_else(|| {
            payloads
                .and_then(|p| p.get(step.step.node_id.as_str()))
                .and_then(|p| p.get("timeoutMs"))
                .and_then(Value::as_u64)
        })
        .or(default_ms)
        .or_else(|| {
            authored
                .defaults
                .attributes
                .get("timeoutMs")
                .and_then(Value::as_u64)
        })
}

pub(super) fn append_local_delivery(
    snapshot: &mut SessionSnapshot,
    execution_index: usize,
    next: Option<&StepId>,
    label: Option<&noko_workflow::model::TransitionLabel>,
    created_at: chrono::DateTime<chrono::Utc>,
) -> Result<(), SequentialRunError> {
    let invalid = || SequentialRunError::Publication("invalid local message delivery".into());
    let execution = &snapshot.executions[execution_index];
    let (Some(next), Some(payload)) = (next, execution.accepted_output.as_ref()) else {
        return Err(invalid());
    };
    let communication_id = CommunicationId::new(format!("local-route-{}", execution.execution_id))
        .map_err(|_| invalid())?;
    if let Some(existing) = snapshot
        .messages
        .iter()
        .find(|message| message.communication_id == communication_id)
    {
        if existing.from_step_id == execution.step_id
            && &existing.to_step_id == next
            && existing.source_step_execution_id == execution.execution_id
            && existing.delivery_kind == MessageDeliveryKind::Direct
            && &existing.payload == payload
        {
            return Ok(());
        }
        return Err(invalid());
    }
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
        payload: payload.clone(),
        created_order,
        created_at,
        // Riela records the label of the selected transition on the message.
        transition_condition: label.map(|label| label.as_str().to_owned()),
    });
    Ok(())
}

/// Persist the commitment with the exact value accepted by this attempt.
pub(super) fn stage_accepted_output(execution: &mut StepExecution, output: Value) {
    execution.output_digest = Some(super::super::rerun::history::commitment(&output));
    execution.accepted_output = Some(output);
}

fn clear_output(execution: &mut StepExecution) {
    execution.accepted_output = None;
    execution.output_digest = None;
    if let Some(metadata) = execution.metadata.as_object_mut() {
        metadata.remove("pendingRoutePublication");
    }
}

pub(super) fn mark_cancelled(execution: &mut StepExecution) {
    clear_output(execution);
    execution.status = ExecutionStatus::Cancelled;
}

pub(super) fn mark_failed(execution: &mut StepExecution) {
    clear_output(execution);
    execution.status = ExecutionStatus::Failed;
}

/// Reconcile a delivered cancellation that won the race against settlement or publication.
pub(super) fn cancel_claimed_race(
    claim: &dyn noko_session::ClaimedSessionStore,
    expected: &SessionSnapshot,
    execution: &ExecutionId,
    already_settled: bool,
    runtime: &SequentialRun<'_>,
) -> Result<SessionSnapshot, SequentialRunError> {
    let mut cancelled = expected.clone();
    let entry = cancelled
        .executions
        .iter_mut()
        .find(|item| &item.execution_id == execution)
        .ok_or(SequentialRunError::InvalidSession)?;
    entry.status = ExecutionStatus::Cancelled;
    entry.failure_kind = Some(FailureKind::Cancelled);
    entry.completed_at = Some(runtime.clock.now());
    clear_output(entry);
    cancelled.status = SessionStatus::Cancelled;
    cancelled.failure_kind = Some(FailureKind::Cancelled);
    cancelled.updated_at = runtime.clock.now();
    if already_settled {
        claim.publish_claimed(expected, &cancelled, execution, true, None)?;
    } else {
        claim.settle_claimed(expected, &cancelled, execution, false)?;
        claim.publish_claimed(&cancelled, &cancelled, execution, true, None)?;
    }
    for observer in runtime.observers {
        observer.on_end(&RunEvent::SessionCancelled);
    }
    Ok(cancelled)
}

/// A cancelled run publishes nothing more, so an execution whose staged output
/// still awaits publication (a fanout wave) ends with the session, as Riela ends
/// running executions, and so does every session its wave admitted. The claim is kept: the host may still record how the run
/// was entered, and the caller releases the reloaded snapshot.
pub(super) fn cancel_staged_execution(
    snapshot: &mut SessionSnapshot,
    runtime: &SequentialRun<'_>,
    claim: &dyn noko_session::ClaimedSessionStore,
) -> Result<(), SequentialRunError> {
    let previous = runtime.store.load(&snapshot.session_id)?;
    let mut cancelled = previous.clone();
    let Some(entry) = cancelled.executions.iter_mut().find(|entry| {
        entry.status == ExecutionStatus::Running && entry.pending_route_publication().is_some()
    }) else {
        return Ok(());
    };
    entry.status = ExecutionStatus::Cancelled;
    entry.failure_kind = Some(FailureKind::Cancelled);
    entry.completed_at = Some(runtime.clock.now());
    clear_output(entry);
    cancelled.status = SessionStatus::Cancelled;
    cancelled.failure_kind = Some(FailureKind::Cancelled);
    cancelled.updated_at = runtime.clock.now();
    // Every child of an already pinned wave ends and is fenced with its caller.
    claim.cancel_claimed_family(&previous, &cancelled)?;
    *snapshot = runtime.store.load(&snapshot.session_id)?;
    Ok(())
}

/// Notify observers of the terminal state persisted in the session snapshot.
pub(super) fn notify_terminal(snapshot: &SessionSnapshot, runtime: &SequentialRun<'_>) {
    let event = match snapshot.status {
        SessionStatus::Failed => RunEvent::SessionFailed,
        SessionStatus::Cancelled => RunEvent::SessionCancelled,
        _ => RunEvent::SessionCompleted,
    };
    for observer in runtime.observers {
        observer.on_end(&event);
    }
}
