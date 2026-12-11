//! Durable budget epochs for resumable local fanout children.
use super::*;
use serde_json::json;

const MAX_FANOUT_BUDGET_EPOCHS: u64 = 8;

fn epoch(snapshot: &SessionSnapshot) -> u64 {
    snapshot
        .metadata
        .pointer("/fanoutBudget/epoch")
        .and_then(Value::as_u64)
        .unwrap_or(0)
}

pub(crate) fn effective_maximum(base: u64, child: &SessionSnapshot) -> u64 {
    base.saturating_mul(epoch(child).saturating_add(1))
}

pub(super) fn on_budget_exhausted(snapshot: &mut SessionSnapshot, is_local_fanout_child: bool) {
    let epoch = epoch(snapshot);
    if is_local_fanout_child && epoch < MAX_FANOUT_BUDGET_EPOCHS {
        snapshot.status = SessionStatus::Suspended;
        snapshot.failure_kind = None;
        if !snapshot.metadata.is_object() {
            snapshot.metadata = json!({});
        }
        snapshot.metadata["fanoutSuspension"] =
            json!({"reason": "maxStepsExceeded", "epoch": epoch});
    } else {
        snapshot.status = SessionStatus::Failed;
        // A cross-workflow callee has no resume epoch: it fails its caller.
        let cross_callee = snapshot
            .metadata
            .get(noko_session::CROSS_WORKFLOW_CALLEE_KEY)
            == Some(&Value::Bool(true));
        snapshot.failure_kind = Some(if is_local_fanout_child || cross_callee {
            FailureKind::BudgetExceeded
        } else {
            FailureKind::MaxStepsExceeded
        });
    }
}

pub(super) fn on_resume(snapshot: &mut SessionSnapshot) {
    if snapshot.status != SessionStatus::Suspended
        || snapshot
            .metadata
            .pointer("/fanoutSuspension/reason")
            .and_then(Value::as_str)
            != Some("maxStepsExceeded")
    {
        return;
    }
    let epoch = snapshot
        .metadata
        .pointer("/fanoutSuspension/epoch")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if !snapshot.metadata["fanoutBudget"].is_object() {
        snapshot.metadata["fanoutBudget"] = json!({});
    }
    snapshot.metadata["fanoutBudget"]["epoch"] = json!(epoch.saturating_add(1));
    if let Some(metadata) = snapshot.metadata.as_object_mut() {
        metadata.remove("fanoutSuspension");
    }
    snapshot.status = SessionStatus::Running;
}

/// Persist the budget advance and status transition together, fenced by the old snapshot.
pub(super) fn resume_budget(
    snapshot: &mut SessionSnapshot,
    runtime: &SequentialRun<'_>,
    claim: Option<&dyn noko_session::ClaimedSessionStore>,
) -> Result<Option<SessionSnapshot>, SequentialRunError> {
    let previous = snapshot.clone();
    on_resume(snapshot);
    if snapshot.status != SessionStatus::Running || previous.status != SessionStatus::Suspended {
        return Ok(None);
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::model::WorkflowId;

    fn snapshot() -> SessionSnapshot {
        let id = SessionId::new("child").unwrap();
        let now = chrono::Utc::now();
        SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({"other": true}),
        }
    }

    #[test]
    fn budget_exhaustion_suspends_local_child() {
        let mut child = snapshot();
        on_budget_exhausted(&mut child, true);
        assert_eq!(child.status, SessionStatus::Suspended);
        assert_eq!(child.failure_kind, None);
        assert_eq!(
            child.metadata["fanoutSuspension"],
            json!({"reason":"maxStepsExceeded", "epoch":0})
        );
        assert_eq!(child.metadata["other"], true);

        child.metadata = json!("legacy metadata");
        on_budget_exhausted(&mut child, true);
        assert_eq!(child.metadata["fanoutSuspension"]["epoch"], 0);
        on_resume(&mut child);
        assert_eq!(child.metadata["fanoutBudget"]["epoch"], 1);
    }

    #[test]
    fn epoch_extends_budget_idempotently() {
        let mut child = snapshot();
        assert_eq!(effective_maximum(7, &child), 7);
        on_budget_exhausted(&mut child, true);
        on_resume(&mut child);
        assert_eq!(child.status, SessionStatus::Running);
        assert_eq!(child.metadata["fanoutBudget"]["epoch"], 1);
        assert!(child.metadata.get("fanoutSuspension").is_none());
        assert_eq!(effective_maximum(7, &child), 14);
        on_resume(&mut child);
        assert_eq!(effective_maximum(7, &child), 14);
        assert_eq!(effective_maximum(u64::MAX, &child), u64::MAX);
    }

    #[test]
    fn epoch_cap_fails_with_budget_exceeded() {
        let mut child = snapshot();
        child.metadata["fanoutBudget"] = json!({"epoch": MAX_FANOUT_BUDGET_EPOCHS});
        on_budget_exhausted(&mut child, true);
        assert_eq!(child.status, SessionStatus::Failed);
        assert_eq!(child.failure_kind, Some(FailureKind::BudgetExceeded));
    }

    #[test]
    fn non_fanout_session_keeps_max_steps_failure() {
        let mut child = snapshot();
        on_budget_exhausted(&mut child, false);
        assert_eq!(child.status, SessionStatus::Failed);
        assert_eq!(child.failure_kind, Some(FailureKind::MaxStepsExceeded));
    }
}
