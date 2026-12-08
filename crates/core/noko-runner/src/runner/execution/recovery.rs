//! Stall replacement planning, budget accounting and non-terminal settlement.
use super::*;
use crate::stall::{
    replacement::StallReplacement,
    resume::{ResumeAction, Settlement, select_resume_action},
};

/// An already charged replacement which has not been recorded yet.
pub(super) struct PendingReplacement {
    previous: ExecutionId,
    settlement: Settlement,
}

impl PendingReplacement {
    /// Linkage recorded on the replacement attempt.
    pub(super) fn input_snapshot(&self) -> Value {
        let (action, restart_index) = match self.settlement {
            Settlement::Rerun { restart_index } => ("rerun", restart_index),
            Settlement::Handover { restart_index, .. } => ("handover", restart_index),
        };
        serde_json::json!({"stallRecovery": {
            "action": action,
            "restartIndex": restart_index,
            "previousExecutionId": self.previous.as_str(),
        }})
    }
}

/// What durable history requires of the next dispatch of a step.
#[derive(Default)]
pub(super) struct RecoveryPlan {
    pub(super) pending: Option<PendingReplacement>,
    /// Dispatch the existing unaccepted handover replacement row again.
    pub(super) redispatch_handover: bool,
}

/// Claimed orphans keep their ambiguity; only unclaimed handover rows are re-entered.
pub(super) fn plan(
    executions: &[StepExecution],
    step_id: &StepId,
    running: Option<usize>,
    claimed: bool,
) -> RecoveryPlan {
    match select_resume_action(executions, step_id) {
        ResumeAction::PendingReplacement {
            execution,
            settlement,
        } => RecoveryPlan {
            pending: Some(PendingReplacement {
                previous: execution.execution_id.clone(),
                settlement,
            }),
            redispatch_handover: false,
        },
        ResumeAction::HandoverOrphan { execution, .. } => RecoveryPlan {
            pending: None,
            redispatch_handover: !claimed
                && running
                    .is_some_and(|index| executions[index].execution_id == execution.execution_id),
        },
        ResumeAction::ReplayPublication { .. } | ResumeAction::Ordinary => RecoveryPlan::default(),
    }
}

/// Step budget already consumed. A replacement reuses its predecessor's charge.
pub(super) fn charged_executions(executions: &[StepExecution]) -> u64 {
    let charged = executions
        .iter()
        .filter(|execution| execution.input_snapshot.get("stallRecovery").is_none())
        .count();
    u64::try_from(charged).unwrap_or(u64::MAX)
}

/// Mark a failed execution as replaced and retain evidence a receipt did not record.
pub(super) fn record_replacement(execution: &mut StepExecution, replacement: &StallReplacement) {
    execution.failure_reason = Some(replacement.failure_reason());
    let StallReplacement::Handover { evidence, .. } = replacement else {
        return;
    };
    if execution.recent_backend_events().is_none() && !evidence.recent_events.is_empty() {
        execution.set_recent_backend_events(Value::Array(evidence.recent_events.clone()));
    }
    if execution.streamed_response_text().is_none() && !evidence.streamed_text.is_empty() {
        execution.set_streamed_response_text(evidence.streamed_text.clone());
    }
}

/// Persistence authority of the attempt being replaced.
pub(super) struct ReplacementSettlement<'a> {
    pub(super) runtime: &'a SequentialRun<'a>,
    pub(super) claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    pub(super) git_record: Option<&'a noko_session::GitAttemptRecord>,
    pub(super) git_disposition: Option<&'a noko_session::GitDisposition>,
}

impl ReplacementSettlement<'_> {
    /// Persist the non-terminal settlement. A returned snapshot means that
    /// cancellation won the race and the run must end with it.
    pub(super) fn persist(
        &self,
        before: &SessionSnapshot,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
    ) -> Result<Option<SessionSnapshot>, SequentialRunError> {
        let runtime = self.runtime;
        if self.git_record.is_none()
            && let Some(claim) = self.claim
        {
            match claim.settle_claimed(before, snapshot, execution_id, false) {
                Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                    return cancel_claimed_race(claim, before, execution_id, false, runtime)
                        .map(Some);
                }
                result => result?,
            }
            match claim.publish_claimed(snapshot, snapshot, execution_id, false, None) {
                Err(StoreError::CancellationPending) if runtime.cancel.is_cancelled() => {
                    return cancel_claimed_race(claim, snapshot, execution_id, true, runtime)
                        .map(Some);
                }
                result => result?,
            }
        } else if let Some(record) = self.git_record {
            runtime
                .store
                .git_finalization_store()
                .ok_or(noko_session::GitLineageError::Unsupported)?
                .settle_git_attempt(
                    record,
                    before,
                    snapshot,
                    self.git_disposition
                        .unwrap_or(&noko_session::GitDisposition::StoppedUnknown),
                )?;
            if let Some(claim) = self.claim {
                claim.publish_claimed(snapshot, snapshot, execution_id, false, None)?;
            }
        } else {
            runtime.store.save(snapshot)?;
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stall::replacement::HandoverEvidence;
    use noko_workflow::model::NodeId;
    use serde_json::json;

    fn execution(id: &str, status: ExecutionStatus) -> StepExecution {
        StepExecution {
            execution_id: ExecutionId::new(id).unwrap(),
            step_id: StepId::new("step").unwrap(),
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: Value::Null,
            accepted_output: None,
            output_digest: None,
            started_at: chrono::Utc::now(),
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }
    }

    #[test]
    fn claimed_handover_orphan_is_not_redispatched() {
        let mut previous = execution("old", ExecutionStatus::Failed);
        previous.failure_kind = Some(FailureKind::Stalled);
        previous.failure_reason = Some("stall_recovery:handover:restart=1:nudges=1".into());
        let mut orphan = execution("new", ExecutionStatus::Running);
        orphan.input_snapshot = json!({"stallRecovery": {
            "action": "handover", "restartIndex": 1, "previousExecutionId": "old",
        }});
        let records = [previous, orphan];
        let step = StepId::new("step").unwrap();
        assert!(plan(&records, &step, Some(1), false).redispatch_handover);
        assert!(!plan(&records, &step, Some(1), true).redispatch_handover);
        assert_eq!(charged_executions(&records), 1);
        assert_eq!(charged_executions(&records[..1]), 1);
    }

    #[test]
    fn evidence_never_overwrites_recorded_values() {
        let replacement = StallReplacement::Handover {
            restart_index: 1,
            nudges: 1,
            evidence: Box::new(HandoverEvidence {
                recent_events: vec![json!({"kind": "captured"})],
                streamed_text: "captured".into(),
            }),
        };
        let mut recorded = execution("a", ExecutionStatus::Failed);
        recorded.set_recent_backend_events(json!([{"kind": "receipt"}]));
        recorded.set_streamed_response_text("receipt".into());
        record_replacement(&mut recorded, &replacement);
        assert_eq!(
            recorded.recent_backend_events(),
            Some(json!([{"kind": "receipt"}]))
        );
        assert_eq!(
            recorded.streamed_response_text().as_deref(),
            Some("receipt")
        );

        let mut empty = execution("b", ExecutionStatus::Failed);
        record_replacement(&mut empty, &replacement);
        assert_eq!(
            empty.recent_backend_events(),
            Some(json!([{"kind": "captured"}]))
        );
        assert_eq!(empty.streamed_response_text().as_deref(), Some("captured"));
    }
}
