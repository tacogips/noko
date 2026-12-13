//! Canonical, deterministic relational projections.
//!
//! Work handover projections support operator-move packets without questions or
//! deliverables and represent their admission checks as true. Decision projections
//! support accept, reject, and full rerun, and represent their payload as zero.
//! Other persisted shapes return an explicit projection error.
use noko_sqlitex::turso::params;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// An exact SQL value. Integer strings are decimal i64 values and blobs are lower-case hex.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "value", rename_all = "snake_case")]
pub enum CanonValue {
    Null,
    Int(String),
    Text(String),
    Blob(String),
}

pub type LogicalRow = BTreeMap<String, CanonValue>;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogicalSnapshot {
    pub tables: BTreeMap<String, Vec<LogicalRow>>,
}

impl LogicalSnapshot {
    /// Sort each table by canonical JSON encoding, independent of database iteration order.
    pub fn normalize(&mut self) {
        for rows in self.tables.values_mut() {
            rows.sort_by_cached_key(|row| serde_json::to_string(row).unwrap_or_default());
        }
    }

    /// Validate canonical encodings and row order when reading persisted snapshots.
    pub fn validate(&self) -> Result<(), String> {
        for (table, rows) in &self.tables {
            for row in rows {
                for value in row.values() {
                    match value {
                        CanonValue::Int(s) => {
                            let n: i64 = s
                                .parse()
                                .map_err(|_| format!("invalid integer in {table}"))?;
                            if n.to_string() != *s {
                                return Err(format!("noncanonical integer in {table}"));
                            }
                        }
                        CanonValue::Blob(s) => {
                            if s.len() % 2 != 0
                                || !s
                                    .bytes()
                                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                            {
                                return Err(format!("noncanonical blob in {table}"));
                            }
                        }
                        CanonValue::Null | CanonValue::Text(_) => {}
                    }
                }
            }
            let encoded: Vec<_> = rows
                .iter()
                .map(|row| serde_json::to_string(row).unwrap_or_default())
                .collect();
            if encoded.windows(2).any(|pair| pair[0] > pair[1]) {
                return Err(format!("unsorted rows in {table}"));
            }
        }
        Ok(())
    }
}

// Keep the SQL projections separate so each modeled table can be reviewed independently.
pub(crate) fn work_tables(tx: &noko_store_sqlite::Tx<'_>) -> Result<serde_json::Value, String> {
    Ok(serde_json::json!({
        "tasks": work_tasks(tx)?,
        "attempts": work_attempts(tx)?,
        "leases": work_leases(tx)?,
        "cancellations": work_cancellations(tx)?,
        "appliedDecisions": work_decisions(tx)?,
        "handovers": work_handovers(tx)?,
    }))
}

fn work_tasks(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    let mut statement = tx
        .connection()
        .prepare("SELECT id,state,fence FROM work_tasks ORDER BY id")
        .map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
            ))
        })
        .map_err(|e| e.to_string())?;
    rows.map(|row| row.map(|(id, state, fence)| serde_json::json!([id, {"state":{"kind":state,"fields":{}},"fence":fence.to_string()}])).map_err(|e| e.to_string())).collect()
}

fn work_attempts(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    let mut statement = tx
        .connection()
        .prepare(
            "SELECT attempt_id,task_id,state,launch_phase FROM work_attempts ORDER BY attempt_id",
        )
        .map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
            ))
        })
        .map_err(|e| e.to_string())?;
    rows.map(|row| row.map(|(id, task, state, phase)| serde_json::json!([id, {"taskId":task,"state":{"kind":state,"fields":{}},"phase":{"kind":phase,"fields":{}}}])).map_err(|e| e.to_string())).collect()
}

fn work_leases(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    let mut statement = tx.connection().prepare("SELECT a.attempt_id,l.fence,l.state FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id ORDER BY a.attempt_id").map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
            ))
        })
        .map_err(|e| e.to_string())?;
    rows.map(|row| row.map(|(id, fence, state)| serde_json::json!([id, {"fence":fence.to_string(),"state":{"kind":state,"fields":{}}}])).map_err(|e| e.to_string())).collect()
}

fn work_cancellations(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    let mut statement = tx.connection().prepare("SELECT a.attempt_id,c.pending FROM work_cancellations c JOIN work_attempts a ON a.session_id=c.session_id ORDER BY a.attempt_id").map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))
        .map_err(|e| e.to_string())?;
    rows.map(|row| {
        row.map(|(id, pending)| serde_json::json!([id, {"acknowledged":pending == 0}]))
            .map_err(|e| e.to_string())
    })
    .collect()
}

fn work_decisions(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    use noko_work::records::{Decision, DecisionKind};
    let mut statement = tx.connection().prepare("SELECT a.decision_id,d.payload_json FROM work_decision_applications a JOIN work_decisions d ON d.id=a.decision_id ORDER BY a.decision_id").map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|e| e.to_string())?;
    rows.map(|row| {
        let (id, payload) = row.map_err(|e| e.to_string())?;
        let decision: Decision = serde_json::from_str(&payload).map_err(|e| e.to_string())?;
        let (kind, result) = match decision.kind {
            DecisionKind::Accept => ("accept", "succeeded"),
            DecisionKind::Reject { .. } => ("reject", "failed"),
            DecisionKind::Rerun { from_step_id: None } => ("rerun", "scheduled"),
            _ => return Err("unsupported decision application projection".into()),
        };
        let producer = serde_json::to_value(decision.producer).map_err(|e| e.to_string())?;
        Ok(serde_json::json!([id, {"taskId":decision.task_id.as_str(),"kind":{"kind":kind,"fields":{}},"producer":{"kind":producer,"fields":{}},"payload":"0","createdAt":decision.created_at.timestamp_millis().to_string(),"result":{"kind":result,"fields":{}}}]))
    }).collect()
}

fn work_handovers(tx: &noko_store_sqlite::Tx<'_>) -> Result<Vec<serde_json::Value>, String> {
    let mut statement = tx
        .connection()
        .prepare("SELECT id,status,payload_json FROM work_handovers ORDER BY id")
        .map_err(|e| e.to_string())?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
            ))
        })
        .map_err(|e| e.to_string())?;
    rows.map(|row| {
        let (id, status, payload) = row.map_err(|e| e.to_string())?;
        let packet: serde_json::Value = serde_json::from_str(&payload).map_err(|e| e.to_string())?;
        // The operator-move fixture has neither questions nor deliverables. Do
        // not invent truth values for packets with richer admission requirements.
        if packet.pointer("/reason/kind").and_then(serde_json::Value::as_str) != Some("operatorMove")
            || packet.get("questions").is_some() || packet.get("deliverables").is_some() {
            return Err("unsupported handover admission projection".into());
        }
        let status = match status.as_str() { "sealed" => "sealed", "transferred" => "consumed", _ => return Err("unsupported handover status".into()) };
        let mut successor = tx.connection().prepare("SELECT attempt_id FROM work_attempts WHERE json_extract(payload_json,'$.takeoverLineage.handoverId')=?1 ORDER BY generation DESC LIMIT 1").map_err(|e| e.to_string())?;
        let mut rows = successor.query(params![&id]).map_err(|e| e.to_string())?;
        let successor: Option<String> = match rows.next().map_err(|e| e.to_string())? { Some(row) => Some(row.get(0).map_err(|e| e.to_string())?), None => None };
        Ok(serde_json::json!([id, {"status":{"kind":status,"fields":{}},"questionsAnswered":true,"checkpointOk":true,"successor":successor}]))
    }).collect()
}

pub(super) fn attempt_session(
    tx: &noko_store_sqlite::Tx<'_>,
    attempt: &str,
) -> Result<String, noko_session::store::StoreError> {
    tx.connection()
        .query_row(
            "SELECT COALESCE((SELECT session_id FROM work_attempts WHERE attempt_id=?1),?1)",
            params![attempt],
            |row| row.get(0),
        )
        .map_err(|error| noko_session::store::StoreError::Backend(error.to_string()))
}

pub(super) fn session_or_sentinel(
    tx: &noko_store_sqlite::Tx<'_>,
    session: &noko_session::model::SessionId,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<noko_session::model::SessionSnapshot, noko_session::store::StoreError> {
    match noko_store_sqlite::session::load(tx, session) {
        Ok(snapshot) => Ok(snapshot),
        Err(noko_session::store::StoreError::NotFound) => {
            Ok(noko_session::model::SessionSnapshot {
                session_id: session.clone(),
                root_session_id: session.clone(),
                parent_session_id: None,
                workflow_id: noko_workflow::model::WorkflowId::new("workflow")
                    .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
                status: noko_session::model::SessionStatus::Created,
                failure_kind: None,
                current_step_id: None,
                created_at: now,
                updated_at: now,
                executions: vec![],
                messages: vec![],
                variables: serde_json::json!({}),
                recovery_lineage: None,
                metadata: serde_json::json!({}),
            })
        }
        Err(error) => Err(error),
    }
}

/// Stage a suspension and reconcile it through the transactional workstore API.
pub(super) fn seal_work_handover(
    tx: &noko_store_sqlite::Tx<'_>,
    task_id: &str,
    attempt_id: &str,
    handover_id: &str,
) -> Result<(), noko_work::workstore::TransitionError> {
    use noko_work::workstore::{TransitionError, report};
    let attempt = noko_work::ids::AttemptId::new(attempt_id.to_string())
        .map_err(|_| TransitionError::InvalidInput)?;
    let session =
        noko_session::model::SessionId::new(attempt_session(tx, attempt_id).map_err(|e| {
            TransitionError::Store(noko_work::error::WorkStoreError::Backend(e.to_string()))
        })?)
        .map_err(|_| TransitionError::InvalidInput)?;
    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .map_err(|_| TransitionError::InvalidInput)?
        .to_utc();
    let mut snapshot = session_or_sentinel(tx, &session, now).map_err(|error| {
        TransitionError::Store(noko_work::error::WorkStoreError::Backend(error.to_string()))
    })?;
    snapshot.status = noko_session::model::SessionStatus::Suspended;
    let mut contract = noko_work::handover::model::HandoverContract {
        guard_policy: serde_json::json!({}),
        properties: Default::default(),
    };
    contract
        .properties
        .insert("resumeStepId".into(), serde_json::json!("resume"));
    let mut packet = noko_work::handover::model::HandoverPacket::new(contract);
    for (key, value) in [
        ("id", serde_json::json!(handover_id.to_string())),
        ("taskId", serde_json::json!(task_id.to_string())),
        ("intentId", serde_json::json!("intent")),
        ("fromAttemptId", serde_json::json!(attempt_id.to_string())),
        ("fromSessionId", serde_json::json!(session.as_str())),
        ("generation", serde_json::json!(1)),
        ("workflow", serde_json::json!({"workflowId":"workflow"})),
        ("reason", serde_json::json!({"kind":"operatorMove"})),
        ("createdAt", serde_json::json!("2026-01-01T00:00:00Z")),
    ] {
        packet.properties.insert(key.into(), value);
    }
    let packet = packet.sealed().map_err(|_| TransitionError::InvalidInput)?;
    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .map_err(|_| TransitionError::InvalidInput)?
        .to_utc();
    let input = report::ReportInput {
        attempt_id: &attempt,
        fence: 1,
        lease_credential: b"report",
        snapshot: &snapshot,
        deliverables: &[],
        handover: Some(&packet),
        now,
    };
    report::stage_suspension(tx, &input)?;
    report::reconcile(tx, input).map(|_| ())
}

/// Execute the available human decision transactions against durable Work records.
/// Lean accepts a broader decision relation; unsupported decision kinds remain
/// explicit invalid inputs instead of being silently turned into another kind.
pub(super) fn apply_work_decision(
    tx: &noko_store_sqlite::Tx<'_>,
    id: &str,
    value: &serde_json::Value,
) -> Result<(), noko_work::workstore::TransitionError> {
    use noko_work::workstore::{TransitionError, start};
    use noko_work::{
        ids::{AttemptId, DecisionId, TaskId},
        records::{Decision, DecisionKind, DecisionProducer},
    };
    if value
        .pointer("/producer/kind")
        .and_then(serde_json::Value::as_str)
        != Some("human")
    {
        return Err(TransitionError::InvalidInput);
    }
    let task = value
        .get("taskId")
        .and_then(serde_json::Value::as_str)
        .ok_or(TransitionError::InvalidInput)?;
    let kind = value
        .pointer("/kind/kind")
        .and_then(serde_json::Value::as_str)
        .ok_or(TransitionError::InvalidInput)?;
    let kind = match kind {
        "accept" => DecisionKind::Accept,
        "reject" => DecisionKind::Reject {
            reason: String::new(),
        },
        "rerun" => DecisionKind::Rerun { from_step_id: None },
        _ => return Err(TransitionError::InvalidInput),
    };
    let expected_result = match kind {
        DecisionKind::Accept => "succeeded",
        DecisionKind::Reject { .. } => "failed",
        DecisionKind::Rerun { .. } => "scheduled",
        _ => unreachable!(),
    };
    if value
        .pointer("/result/kind")
        .and_then(serde_json::Value::as_str)
        != Some(expected_result)
        || value.get("payload").and_then(serde_json::Value::as_str) != Some("0")
    {
        return Err(TransitionError::InvalidInput);
    }
    let created_at = value
        .get("createdAt")
        .and_then(serde_json::Value::as_str)
        .and_then(|v| v.parse::<i64>().ok())
        .and_then(chrono::DateTime::from_timestamp_millis)
        .ok_or(TransitionError::InvalidInput)?;
    let task_id = TaskId::new(task).map_err(|_| TransitionError::InvalidInput)?;
    let attempt_id: String = tx.connection().query_row(
        "SELECT COALESCE((SELECT attempt_id FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC LIMIT 1), ?1)",
        params![task], |row| row.get(0),
    ).map_err(|e| TransitionError::Store(noko_work::error::WorkStoreError::Backend(e.to_string())))?;
    let version: i64 = tx
        .connection()
        .query_row(
            "SELECT COALESCE((SELECT version FROM work_tasks WHERE id=?1), 0)",
            params![task],
            |row| row.get(0),
        )
        .map_err(|e| {
            TransitionError::Store(noko_work::error::WorkStoreError::Backend(e.to_string()))
        })?;
    let version = u64::try_from(version).map_err(|_| TransitionError::InvalidInput)?;
    let decision = Decision {
        id: DecisionId::new(id.to_string()).map_err(|_| TransitionError::InvalidInput)?,
        task_id,
        attempt_id: Some(AttemptId::new(attempt_id).map_err(|_| TransitionError::InvalidInput)?),
        producer: DecisionProducer::Human,
        kind,
        reason: String::new(),
        caused_by: vec![],
        created_at,
    };
    if matches!(decision.kind, DecisionKind::Rerun { .. }) {
        start::apply_human_full_rerun(tx, version, &decision)
    } else {
        start::apply_human_terminal_decision(tx, version, &decision)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_integer_and_sorted_rows() {
        let mut snapshot = LogicalSnapshot::default();
        let mut a = LogicalRow::new();
        a.insert("value".into(), CanonValue::Int(i64::MAX.to_string()));
        let mut b = LogicalRow::new();
        b.insert("value".into(), CanonValue::Int(i64::MIN.to_string()));
        snapshot.tables.insert("test".into(), vec![a, b]);
        snapshot.normalize();
        assert!(snapshot.validate().is_ok());
        let serialized = serde_json::to_string(&snapshot).unwrap();
        assert!(serialized.contains(&i64::MAX.to_string()));
        assert!(serialized.contains(&i64::MIN.to_string()));
    }
}
