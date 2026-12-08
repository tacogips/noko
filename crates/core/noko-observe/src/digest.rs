//! Projection of a persisted snapshot into a compact progress view.
use chrono::{DateTime, Utc};
use noko_session::{ExecutionStatus, FailureKind, SessionId, SessionSnapshot, SessionStatus};
use noko_workflow::model::ids::WorkflowId;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// Read-only summary of a session snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProgressDigest {
    pub session_id: SessionId,
    pub parent_session_id: Option<SessionId>,
    pub workflow_id: WorkflowId,
    pub status: SessionStatus,
    pub previous_status: Option<SessionStatus>,
    pub failure_kind: Option<FailureKind>,
    pub current_step: Option<String>,
    pub current_stage: Option<String>,
    pub new_execution_count: usize,
    pub effective_step_budget: Option<usize>,
    pub gate_visit_counts: BTreeMap<String, usize>,
    pub latest_backend_event_age_ms: Option<u64>,
    pub active_backend: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}
fn number(value: &Value) -> Option<usize> {
    value.as_u64().and_then(|n| usize::try_from(n).ok())
}
fn event_time(value: &Value) -> Option<DateTime<Utc>> {
    let time = value
        .as_str()
        .or_else(|| value.get("timestamp").and_then(Value::as_str))
        .or_else(|| value.get("observedAt").and_then(Value::as_str))
        .or_else(|| value.get("at").and_then(Value::as_str))?;
    DateTime::parse_from_rfc3339(time)
        .ok()
        .map(|t| t.with_timezone(&Utc))
}
fn event_times(value: &Value) -> Vec<DateTime<Utc>> {
    if let Some(items) = value.as_array() {
        items.iter().filter_map(event_time).collect()
    } else {
        event_time(value).into_iter().collect()
    }
}
/// Summarize a snapshot. Event timestamps in the future have age zero.
#[must_use]
pub fn summarize_snapshot(snapshot: &SessionSnapshot, now: DateTime<Utc>) -> ProgressDigest {
    let metadata = &snapshot.metadata;
    let effective_step_budget = metadata
        .get("effectiveStepBudget")
        .and_then(number)
        .or_else(|| metadata.pointer("/stepBudget/limit").and_then(number));
    let persisted = metadata
        .get("gateVisitCounts")
        .or_else(|| metadata.pointer("/convergence/gates"))
        .and_then(Value::as_object);
    let mut gate_visit_counts = BTreeMap::new();
    if let Some(gates) = persisted {
        for (id, value) in gates {
            if let Some(count) = number(value)
                .or_else(|| value.get("totalVisits").and_then(number))
                .or_else(|| value.get("total_visits").and_then(number))
                .or_else(|| value.get("blockingVisitCount").and_then(number))
                .or_else(|| value.get("blocking_visit_count").and_then(number))
            {
                gate_visit_counts.insert(id.clone(), count);
            }
        }
    } else {
        // Failed and cancelled attempts, including stall-replaced ones, are not visits.
        for execution in snapshot.executions.iter().filter(|execution| {
            !matches!(
                execution.status,
                ExecutionStatus::Failed | ExecutionStatus::Cancelled
            )
        }) {
            if let Some(id) = execution.metadata.get("gateId").and_then(Value::as_str) {
                *gate_visit_counts.entry(id.to_owned()).or_insert(0) += 1;
            }
        }
    }
    let latest = snapshot
        .executions
        .iter()
        .filter_map(|e| e.recent_backend_events())
        .flat_map(|v| event_times(&v))
        .max();
    let running = snapshot
        .executions
        .iter()
        .rev()
        .find(|e| e.status == ExecutionStatus::Running);
    let active_backend = running
        .and_then(|e| e.backend.as_ref().filter(|b| !b.is_empty()))
        .or_else(|| {
            running.and_then(|_| {
                snapshot
                    .executions
                    .iter()
                    .rev()
                    .filter_map(|e| e.backend.as_ref())
                    .find(|b| !b.is_empty())
            })
        })
        .cloned();
    ProgressDigest {
        session_id: snapshot.session_id.clone(),
        parent_session_id: snapshot.parent_session_id.clone(),
        workflow_id: snapshot.workflow_id.clone(),
        status: snapshot.status,
        previous_status: metadata
            .get("previousStatus")
            .and_then(|v| serde_json::from_value(v.clone()).ok()),
        failure_kind: snapshot.failure_kind.clone(),
        current_step: snapshot.current_step_id.as_ref().map(ToString::to_string),
        current_stage: metadata
            .get("currentStage")
            .and_then(Value::as_str)
            .map(str::to_owned),
        new_execution_count: snapshot
            .executions
            .iter()
            .filter(|e| e.imported_from().is_none())
            .count(),
        effective_step_budget,
        gate_visit_counts,
        latest_backend_event_age_ms: latest
            .map(|t| u64::try_from((now - t).num_milliseconds()).unwrap_or(0)),
        active_backend,
        created_at: snapshot.created_at,
        updated_at: snapshot.updated_at,
    }
}
