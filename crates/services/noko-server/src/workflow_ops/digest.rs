//! Deterministic, bounded projection of a previous terminal session.
use noko_session::{ExecutionStatus, SessionSnapshot, StepExecution};
use serde_json::{Value, json};
use std::collections::BTreeSet;

fn text(value: Option<String>, limit: usize, truncated: &mut bool) -> Value {
    value.map_or(Value::Null, |s| {
        let clipped: String = s.chars().take(limit).collect();
        *truncated |= clipped.len() < s.len();
        Value::String(clipped)
    })
}
fn serialized(value: &impl serde::Serialize) -> Option<String> {
    serde_json::to_string(value).ok()
}
fn serialized_value(value: &Value) -> Option<String> {
    let mut value = value.clone();
    value.sort_all_objects();
    serde_json::to_string(&value).ok()
}
fn entry(e: &StepExecution, max_chars: usize) -> Value {
    let mut truncated = false;
    let mut result = json!({
        "stepId": text(Some(e.step_id.to_string()), max_chars, &mut truncated),
        "nodeId": text(Some(e.node_id.to_string()), max_chars, &mut truncated),
        "stepExecutionId": text(Some(e.execution_id.to_string()), max_chars, &mut truncated),
        "attempt": e.attempt,
        "status": text(serialized(&e.status).and_then(|s| serde_json::from_str::<String>(&s).ok()), max_chars, &mut truncated),
        "failureKind": text(e.failure_kind.as_ref().and_then(serialized).and_then(|s| serde_json::from_str::<String>(&s).ok()), max_chars, &mut truncated),
        "failureReason": text(e.failure_reason.clone(), max_chars, &mut truncated),
        "inputSnapshot": text((!e.input_snapshot.is_null()).then(|| serialized_value(&e.input_snapshot)).flatten(), max_chars, &mut truncated),
        "acceptedOutput": text(e.accepted_output.as_ref().and_then(serialized_value), max_chars, &mut truncated),
        "usage": text((e.tokens != 0 || e.cost != 0 || e.duration_ms != 0).then(|| serialized_value(&json!({"tokens": e.tokens, "cost": e.cost, "durationMs": e.duration_ms}))).flatten(), max_chars, &mut truncated),
    });
    if truncated {
        result["truncated"] = Value::Bool(true);
    }
    result
}

pub(super) fn build(
    session: &SessionSnapshot,
    excluded: &BTreeSet<String>,
    max_steps: usize,
    max_chars: usize,
) -> (Value, Vec<Value>) {
    let mut executions: Vec<_> = session
        .executions
        .iter()
        .filter(|e| !excluded.contains(e.node_id.as_str()))
        .collect();
    let count = executions.len();
    executions.sort_by(|a, b| {
        let priority = |e: &StepExecution| e.status == ExecutionStatus::Failed || e.attempt > 1;
        priority(b)
            .cmp(&priority(a))
            .then_with(|| b.started_at.cmp(&a.started_at))
            .then_with(|| b.execution_id.as_str().cmp(a.execution_id.as_str()))
    });
    executions.truncate(max_steps);
    executions.sort_by(|a, b| {
        a.started_at
            .cmp(&b.started_at)
            .then_with(|| a.execution_id.as_str().cmp(b.execution_id.as_str()))
    });
    let mut evidence = vec![json!({"kind":"session", "id":session.session_id.as_str()})];
    evidence.extend(
        executions
            .iter()
            .map(|e| json!({"kind":"stepExecution", "id":e.execution_id.as_str()})),
    );
    (
        json!({"sessionId":session.session_id.as_str(), "workflowStatus":session.status, "stepExecutions":executions.iter().map(|e| entry(e, max_chars)).collect::<Vec<_>>(), "omittedCount":count - executions.len()}),
        evidence,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{TimeZone, Utc};
    use noko_session::{ExecutionId, SessionId, SessionStatus};
    use noko_workflow::model::{NodeId, StepId, WorkflowId};

    fn execution(
        id: &str,
        node: &str,
        time: i64,
        status: ExecutionStatus,
        attempt: u32,
    ) -> StepExecution {
        StepExecution {
            execution_id: ExecutionId::new(id).unwrap(),
            step_id: StepId::new(id).unwrap(),
            node_id: NodeId::new(node).unwrap(),
            attempt,
            status,
            failure_kind: None,
            failure_reason: Some("x".repeat(120)),
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: Utc.timestamp_opt(time, 0).unwrap(),
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: Value::Null,
        }
    }
    #[test]
    fn prioritizes_failures_and_retries_then_orders_clips_and_excludes() {
        let time = Utc.timestamp_opt(0, 0).unwrap();
        let session = SessionSnapshot {
            session_id: SessionId::new("previous").unwrap(),
            root_session_id: SessionId::new("previous").unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("example").unwrap(),
            status: SessionStatus::Failed,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![
                execution("ordinary", "normal", 4, ExecutionStatus::Completed, 1),
                execution("retry", "normal", 3, ExecutionStatus::Completed, 2),
                execution("failed", "normal", 2, ExecutionStatus::Failed, 1),
                execution("excluded", "context", 5, ExecutionStatus::Failed, 1),
            ],
            messages: vec![],
            variables: Value::Null,
            recovery_lineage: None,
            metadata: Value::Null,
        };
        let (digest, evidence) = build(&session, &BTreeSet::from(["context".into()]), 2, 100);
        assert_eq!(digest["omittedCount"], 1);
        assert_eq!(digest["stepExecutions"][0]["stepExecutionId"], "failed");
        assert_eq!(digest["stepExecutions"][1]["stepExecutionId"], "retry");
        assert_eq!(
            digest["stepExecutions"][0]["failureReason"]
                .as_str()
                .unwrap()
                .len(),
            100
        );
        assert_eq!(digest["stepExecutions"][0]["truncated"], true);
        assert_eq!(
            evidence,
            vec![
                json!({"kind":"session", "id":"previous"}),
                json!({"kind":"stepExecution", "id":"failed"}),
                json!({"kind":"stepExecution", "id":"retry"})
            ]
        );
        assert_eq!(
            build(&session, &BTreeSet::from(["context".into()]), 2, 100),
            (digest, evidence)
        );
    }
}
