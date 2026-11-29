//! Durable stall-recovery resume classification.

use noko_session::{ExecutionStatus, FailureKind, StepExecution};
use noko_workflow::model::StepId;
use serde_json::Value;

/// Canonical settled action and its one-based restart index.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Settlement {
    Rerun { restart_index: u32 },
    Handover { restart_index: u32, nudges: u32 },
}

fn numeric_prefix(value: &str) -> Option<(u32, &str)> {
    let end = value.bytes().take_while(u8::is_ascii_digit).count();
    if end == 0 {
        return None;
    }
    let number = value[..end].parse().ok()?;
    Some((number, &value[end..]))
}

/// Parse a canonical settlement marker only on a failed, stalled execution.
#[must_use]
pub fn settlement(execution: &StepExecution) -> Option<Settlement> {
    if execution.status != ExecutionStatus::Failed
        || execution.failure_kind != Some(FailureKind::Stalled)
    {
        return None;
    }
    let reason = execution.failure_reason.as_deref()?;
    if let Some(value) = reason.strip_prefix("stall_recovery:rerun:restart=") {
        let (restart_index, suffix) = numeric_prefix(value)?;
        return (restart_index > 0 && (suffix.is_empty() || suffix.starts_with(';')))
            .then_some(Settlement::Rerun { restart_index });
    }
    let value = reason.strip_prefix("stall_recovery:handover:restart=")?;
    let (restart_index, rest) = numeric_prefix(value)?;
    let (nudges, suffix) = numeric_prefix(rest.strip_prefix(":nudges=")?)?;
    (restart_index > 0 && (suffix.is_empty() || suffix.starts_with(';'))).then_some(
        Settlement::Handover {
            restart_index,
            nudges,
        },
    )
}

fn trailing<'a>(executions: &'a [StepExecution], step: &StepId) -> &'a [StepExecution] {
    let start = executions
        .iter()
        .rposition(|execution| {
            &execution.step_id != step
                || execution.status == ExecutionStatus::Completed
                || execution.imported_from().is_some()
        })
        .map_or(0, |index| index + 1);
    &executions[start..]
}

/// Count settled restart charges in the active same-step trailing slice.
#[must_use]
pub fn reconstruct_charge(executions: &[StepExecution], step: &StepId) -> usize {
    trailing(executions, step)
        .iter()
        .filter(|execution| settlement(execution).is_some())
        .count()
}

/// Highest-priority resume action. References point into the durable snapshot.
#[derive(Debug, PartialEq)]
pub enum ResumeAction<'a> {
    ReplayPublication {
        execution: &'a StepExecution,
    },
    PendingReplacement {
        execution: &'a StepExecution,
        settlement: Settlement,
    },
    HandoverOrphan {
        execution: &'a StepExecution,
        previous: &'a StepExecution,
        linkage: &'a Value,
    },
    Ordinary,
}

/// Classify resume without mutating or dispatching the attempt.
#[must_use]
pub fn select_resume_action<'a>(
    executions: &'a [StepExecution],
    step: &StepId,
) -> ResumeAction<'a> {
    let relevant = trailing(executions, step);
    let Some(last) = relevant.last() else {
        return ResumeAction::Ordinary;
    };
    if last.status == ExecutionStatus::Running
        && last.pending_route_publication().is_some()
        && last.accepted_output.is_some()
    {
        return ResumeAction::ReplayPublication { execution: last };
    }
    if let Some(settlement) = settlement(last) {
        return ResumeAction::PendingReplacement {
            execution: last,
            settlement,
        };
    }
    if last.status == ExecutionStatus::Running && last.accepted_output.is_none() {
        let linkage = last.input_snapshot.get("stallRecovery");
        if let Some(linkage) = linkage
            && linkage.get("action").and_then(Value::as_str) == Some("handover")
            && let Some(id) = linkage.get("previousExecutionId").and_then(Value::as_str)
            && let Some(previous) = relevant
                .iter()
                .find(|item| item.execution_id.as_str() == id)
            && matches!(settlement(previous), Some(Settlement::Handover { .. }))
        {
            return ResumeAction::HandoverOrphan {
                execution: last,
                previous,
                linkage,
            };
        }
    }
    ResumeAction::Ordinary
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::ExecutionId;
    use noko_workflow::model::NodeId;
    use serde_json::json;

    fn exec(id: &str, step: &str, status: ExecutionStatus) -> StepExecution {
        StepExecution {
            execution_id: ExecutionId::new(id).unwrap(),
            step_id: StepId::new(step).unwrap(),
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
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
    fn handover(id: &str) -> StepExecution {
        let mut item = exec(id, "step", ExecutionStatus::Failed);
        item.failure_kind = Some(FailureKind::Stalled);
        item.failure_reason =
            Some("stall_recovery:handover:restart=1:nudges=2; attempt stalled".into());
        item
    }
    #[test]
    fn charges_only_canonical_settled_tail() {
        let mut malformed = handover("bad");
        malformed.failure_reason = Some("stall_recovery:handover:restart=1x:nudges=2".into());
        let records = vec![
            handover("old"),
            exec("boundary", "other", ExecutionStatus::Failed),
            handover("new"),
            malformed,
        ];
        assert_eq!(
            reconstruct_charge(&records, &StepId::new("step").unwrap()),
            1
        );
    }
    #[test]
    fn replay_precedes_handover_reconstruction() {
        let previous = handover("old");
        let mut orphan = exec("new", "step", ExecutionStatus::Running);
        orphan.input_snapshot = json!({"stallRecovery":{"action":"handover","previousExecutionId":"old","restartIndex":1}});
        let step = StepId::new("step").unwrap();
        let records = vec![previous, orphan.clone()];
        assert!(matches!(
            select_resume_action(&records, &step),
            ResumeAction::HandoverOrphan { .. }
        ));
        orphan.set_pending_route_publication(json!({}));
        orphan.accepted_output = Some(json!({"ok":true}));
        let staged = vec![records[0].clone(), orphan];
        assert!(matches!(
            select_resume_action(&staged, &step),
            ResumeAction::ReplayPublication { .. }
        ));
        assert_eq!(reconstruct_charge(&staged, &step), 1);
    }
    #[test]
    fn rejects_unlinked_or_noncanonical_handover() {
        let mut orphan = exec("new", "step", ExecutionStatus::Running);
        orphan.input_snapshot =
            json!({"stallRecovery":{"action":"handover","previousExecutionId":"missing"}});
        assert_eq!(
            select_resume_action(&[handover("old"), orphan], &StepId::new("step").unwrap()),
            ResumeAction::Ordinary
        );
    }
}
