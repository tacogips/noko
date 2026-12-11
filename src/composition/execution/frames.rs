use noko_runner::loop_guard::run_events;
use noko_session::{ExecutionStatus, RunEvent, SessionSnapshot, StepExecution};
use serde::Serialize;

/// Durable events derived from successive snapshots.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all_fields = "camelCase")]
pub(crate) enum Frame {
    #[serde(rename = "agentSilenceWarning")]
    AgentSilenceWarning {
        session_id: String,
        step_id: String,
        execution_id: String,
        silent_ms: u64,
    },
    #[serde(rename = "session.started")]
    SessionStarted { snapshot: SessionSnapshot },
    #[serde(rename = "step.completed")]
    StepCompleted { execution: StepExecution },
    #[serde(rename = "session.finished")]
    SessionFinished { snapshot: SessionSnapshot },
    /// `loop_stall` and `budget_exceeded`, which carry their own Riela type tag.
    #[serde(untagged)]
    Loop(RunEvent),
}

pub(crate) fn diff(before: Option<&SessionSnapshot>, after: &SessionSnapshot) -> Vec<Frame> {
    let mut result = Vec::new();
    if before.is_none() {
        result.push(Frame::SessionStarted {
            snapshot: after.clone(),
        });
    }
    for execution in &after.executions {
        if execution.status == ExecutionStatus::Running {
            continue;
        }
        let emitted = before.is_some_and(|previous| {
            previous.executions.iter().any(|old| {
                old.execution_id == execution.execution_id && old.status != ExecutionStatus::Running
            })
        });
        if !emitted {
            result.push(Frame::StepCompleted {
                execution: execution.clone(),
            });
        }
    }
    let emitted = before.map_or(0, |previous| run_events(&previous.metadata).len());
    result.extend(
        run_events(&after.metadata)
            .into_iter()
            .skip(emitted)
            .map(Frame::Loop),
    );
    if after.status.is_terminal() && !before.is_some_and(|s| s.status.is_terminal()) {
        result.push(Frame::SessionFinished {
            snapshot: after.clone(),
        });
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn frames_diff_is_lossless() {
        let snapshot: SessionSnapshot = serde_json::from_value(json!({
            "sessionId":"s", "rootSessionId":"s", "parentSessionId":null,
            "workflowId":"w", "status":"completed", "failureKind":null,
            "currentStepId":null, "createdAt":"2026-01-01T00:00:00Z", "updatedAt":"2026-01-01T00:00:00Z",
            "executions":[{"executionId":"e", "stepId":"a", "nodeId":"a", "attempt":1, "status":"completed", "failureKind":null,
              "failureReason":null, "inputSnapshot":{}, "acceptedOutput":{"x":1}, "outputDigest":null,
              "startedAt":"2026-01-01T00:00:00Z", "completedAt":"2026-01-01T00:00:00Z", "tokens":0, "cost":0, "durationMs":0, "backend":null, "metadata":{}}],
            "messages":[], "variables":{}, "recoveryLineage":null, "metadata":{}
        })).unwrap();
        let frames = diff(None, &snapshot);
        assert_eq!(frames.len(), 3);
        assert!(
            matches!(&frames[1], Frame::StepCompleted { execution } if execution == &snapshot.executions[0])
        );
        assert!(diff(Some(&snapshot), &snapshot).is_empty());
        assert_eq!(
            serde_json::to_value(&frames[2]).unwrap()["type"],
            "session.finished"
        );
    }
    #[test]
    fn loop_run_events_keep_the_riela_wire_shape_and_emit_once() {
        let event = json!({
            "type": "budget_exceeded", "workflowId": "w", "sessionId": "s", "status": "running",
            "currentStepId": "b", "loopBudgetDiagnostic": "d", "loopBudgetAction": "fail",
            "loopBudgetConsumedTokens": 12, "loopBudgetMaxTotalTokens": 10, "nodeExecutions": 1
        });
        let session = |events: serde_json::Value| -> SessionSnapshot {
            serde_json::from_value(json!({
                "sessionId":"s", "rootSessionId":"s", "parentSessionId":null,
                "workflowId":"w", "status":"running", "failureKind":null, "currentStepId":"b",
                "createdAt":"2026-01-01T00:00:00Z", "updatedAt":"2026-01-01T00:00:00Z",
                "executions":[], "messages":[], "variables":{}, "recoveryLineage":null,
                "metadata":{"runEvents": events}
            }))
            .unwrap()
        };
        let before = session(json!([]));
        let after = session(json!([event]));
        let frames = diff(Some(&before), &after);
        assert_eq!(frames.len(), 1);
        assert_eq!(serde_json::to_value(&frames[0]).unwrap(), event);
        assert!(diff(Some(&after), &after).is_empty());
    }
}
