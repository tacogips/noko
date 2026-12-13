//! Handover reads and atomic answer persistence.
use std::collections::HashMap;
use std::path::Path;

use noko_sqlitex::turso::{Connection, OptionalExtension, params};
use noko_store_sqlite::Tx;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::enums::TaskState;
use crate::error::{WorkStoreError, backend};
use crate::handover::answer_schema::{ValidatorOptions, validate_handover_answer};
use crate::handover::model::HandoverPacket;
use crate::records::{Decision, DecisionKind};
use crate::task::Task;

/// A verified handover and its associated store state.
#[derive(Debug, Clone, PartialEq)]
pub struct StoredHandover {
    pub task_id: String,
    pub session_id: Option<String>,
    pub status: String,
    pub packet: HandoverPacket,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
/// A question and its schema inside a sealed packet.
pub struct HandoverQuestion {
    pub id: String,
    pub answer_schema: Value,
}

/// An identified packet and its verified store state.
#[derive(Debug, Clone, PartialEq)]
pub struct IdentifiedHandover {
    pub id: String,
    pub handover: StoredHandover,
}

/// Read the latest packet for a task without creating a store.
pub fn latest_handover(
    root: &Path,
    task_id: &str,
) -> Result<Option<StoredHandover>, WorkStoreError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(None);
    };
    let conn = db.connection();
    if !table_exists(conn, "work_handovers")? {
        return Ok(None);
    }
    let id: Option<String> = conn.query_row(
        "SELECT id FROM work_handovers WHERE task_id=?1 ORDER BY json_extract(payload_json,'$.createdAt') DESC, id DESC LIMIT 1",
        params![task_id], |row| row.get(0),
    ).optional().map_err(backend)?;
    id.map(|id| load_verified(conn, &id))
        .transpose()
        .map(Option::flatten)
}

/// Read the latest sealed handover for each nonterminal task.
/// Every returned packet is checked against its canonical digest.
pub fn awaiting_handovers(root: &Path) -> Result<Vec<IdentifiedHandover>, WorkStoreError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(Vec::new());
    };
    let conn = db.connection();
    if !table_exists(conn, "work_handovers")? || !table_exists(conn, "work_tasks")? {
        return Ok(Vec::new());
    }
    let mut statement = conn.prepare(
        "SELECT h.id FROM work_handovers h JOIN work_tasks t ON t.id=h.task_id \
         WHERE h.status='sealed' AND t.state NOT IN ('succeeded','failed','cancelled','superseded') \
         AND h.id=(SELECT newer.id FROM work_handovers newer WHERE newer.task_id=h.task_id \
         ORDER BY json_extract(newer.payload_json,'$.createdAt') DESC, newer.id DESC LIMIT 1) \
         ORDER BY json_extract(h.payload_json,'$.createdAt'), h.id",
    ).map_err(backend)?;
    let ids = statement
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(backend)?;
    let mut result = Vec::new();
    for id in ids {
        let id = id.map_err(backend)?;
        let handover = load_verified(conn, &id)?
            .ok_or_else(|| WorkStoreError::Backend("handover disappeared during read".into()))?;
        result.push(IdentifiedHandover { id, handover });
    }
    Ok(result)
}

/// Load and verify a packet without creating a database or sidecar files.
pub fn load_handover(root: &Path, id: &str) -> Result<Option<StoredHandover>, WorkStoreError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(None);
    };
    if !table_exists(db.connection(), "work_handovers")? {
        return Ok(None);
    }
    load_verified(db.connection(), id)
}

pub(super) fn load_verified(
    conn: &Connection,
    id: &str,
) -> Result<Option<StoredHandover>, WorkStoreError> {
    let row: Option<(String, Option<String>, String, String, String)> = conn
        .query_row(
            "SELECT task_id, session_id, status, json(payload_json), digest FROM work_handovers WHERE id=?1",
            params![id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
        )
        .optional()
        .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    let Some((task_id, session_id, status, payload, digest)) = row else {
        return Ok(None);
    };
    if payload.len() > crate::handover::model::PACKET_MAX_BYTES {
        return Err(WorkStoreError::HandoverDigestMismatch);
    }
    let packet: HandoverPacket =
        serde_json::from_str(&payload).map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    let actual = packet
        .canonical_digest()
        .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    if packet.digest != digest
        || actual != digest
        || packet.properties.get("taskId").and_then(Value::as_str) != Some(task_id.as_str())
    {
        return Err(WorkStoreError::HandoverDigestMismatch);
    }
    if packet.contract.properties.contains_key("continuation") {
        crate::handover::continuation::verify_stage_packet(&packet)
            .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
        if packet.contract.properties.contains_key("continuation") {
            let task = super::transition::load_task(conn, &task_id)
                .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
            if serde_json::to_value(task.guard)
                .map_err(|_| WorkStoreError::HandoverDigestMismatch)?
                != packet.contract.guard_policy
            {
                return Err(WorkStoreError::HandoverDigestMismatch);
            }
        }
        let graph = authenticated_graph(conn, &packet)?;
        crate::handover::continuation::verify_graph(&packet, &graph)
            .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
        let source = packet
            .properties
            .get("fromSessionId")
            .and_then(Value::as_str)
            .ok_or(WorkStoreError::HandoverDigestMismatch)?;
        if session_id.as_deref() != Some(source) {
            return Err(WorkStoreError::HandoverDigestMismatch);
        }
        let step: Option<String> = conn.query_row(
                "SELECT json_extract(header_json,'$.currentStepId') FROM workflow_runtime_snapshots WHERE session_id=?1 AND json_extract(header_json,'$.status')='suspended' AND json_extract(header_json,'$.workflowId')=?2",
                params![source, packet.properties["workflow"]["workflowId"].as_str()], |row| row.get(0),
            ).map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
        if step.as_deref()
            != packet
                .contract
                .properties
                .get("resumeStepId")
                .and_then(Value::as_str)
        {
            return Err(WorkStoreError::HandoverDigestMismatch);
        }
    }
    Ok(Some(StoredHandover {
        task_id,
        session_id,
        status,
        packet,
    }))
}

/// Reconstruct the graph from the source attempt's durable admission, without
/// loading the separately stored execution payloads or credentials.
pub(super) fn authenticated_graph(
    conn: &Connection,
    packet: &HandoverPacket,
) -> Result<noko_workflow::model::WorkflowGraph, WorkStoreError> {
    let field = |key: &str| packet.properties.get(key).and_then(Value::as_str);
    let source = field("fromSessionId").ok_or(WorkStoreError::HandoverDigestMismatch)?;
    let attempt = field("fromAttemptId").ok_or(WorkStoreError::HandoverDigestMismatch)?;
    let task = field("taskId").ok_or(WorkStoreError::HandoverDigestMismatch)?;
    let workflow = packet
        .properties
        .get("workflow")
        .and_then(|v| v.get("workflowId"))
        .and_then(Value::as_str)
        .ok_or(WorkStoreError::HandoverDigestMismatch)?;
    let authored: String = conn.query_row(
        "SELECT json_extract(d.admission_json,'$.workflowEvidence.workflow') FROM workflow_execution_admissions d JOIN workflow_execution_owners o ON o.session_id=d.session_id JOIN work_attempts a ON a.session_id=d.session_id WHERE d.session_id=?1 AND a.attempt_id=?2 AND a.task_id=?3 AND o.workflow_name=?4 AND json_extract(d.admission_json,'$.sessionId')=?1 AND json_extract(d.admission_json,'$.attemptId')=?2 AND json_extract(d.admission_json,'$.taskId')=?3 AND json_extract(d.admission_json,'$.kind') IN ('workStart','workTakeover')",
        params![source, attempt, task, workflow], |row| row.get(0),
    ).map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    if authored.len() > 8 * 1024 * 1024 {
        return Err(WorkStoreError::HandoverDigestMismatch);
    }
    let authored: noko_workflow::model::AuthoredWorkflow =
        serde_json::from_str(&authored).map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    if authored.id.as_str() != workflow {
        return Err(WorkStoreError::HandoverDigestMismatch);
    }
    let definition = noko_workflow::model::WorkflowDefinition::materialize(authored)
        .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    Ok(noko_workflow::model::WorkflowGraph {
        steps: definition
            .steps()
            .iter()
            .map(|step| step.id.clone())
            .collect(),
        transitions: definition.transitions().to_vec(),
    })
}

/// Read the newest typed answer without creating the store or searching decision reasons.
pub fn latest_answer(
    root: &Path,
    handover_id: &str,
    question_id: &str,
) -> Result<Option<Value>, WorkStoreError> {
    Ok(latest_answers(root, &[(handover_id, question_id)])?
        .into_iter()
        .next()
        .flatten())
}

/// Read the newest typed answer for each `(handover_id, question_id)` pair with one
/// database open and one newest-first scan. The result is aligned with `pairs`; for
/// every pair the newest matching decision (highest rowid) wins.
pub fn latest_answers(
    root: &Path,
    pairs: &[(&str, &str)],
) -> Result<Vec<Option<Value>>, WorkStoreError> {
    let mut answers: Vec<Option<Value>> = vec![None; pairs.len()];
    if pairs.is_empty() {
        return Ok(answers);
    }
    let Some(db) = super::open_read_only(root)? else {
        return Ok(answers);
    };
    let conn = db.connection();
    if !table_exists(conn, "work_decisions")? {
        return Ok(answers);
    }
    let mut pending: HashMap<(String, String), Vec<usize>> = HashMap::new();
    for (index, pair) in pairs.iter().enumerate() {
        pending
            .entry((pair.0.to_owned(), pair.1.to_owned()))
            .or_default()
            .push(index);
    }
    let mut statement = conn
        .prepare("SELECT payload_json FROM work_decisions ORDER BY rowid DESC")
        .map_err(backend)?;
    let rows = statement
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(backend)?;
    for row in rows {
        let payload = row.map_err(backend)?;
        let decision: Decision = serde_json::from_str(&payload).map_err(backend)?;
        if let DecisionKind::Answer {
            handover_id: id,
            question_id: question,
            answer,
        } = decision.kind
            && let Some(indexes) = pending.remove(&(id.as_str().to_owned(), question))
        {
            for index in indexes {
                answers[index] = Some(answer.clone());
            }
            if pending.is_empty() {
                break;
            }
        }
    }
    Ok(answers)
}

/// Identifiers supplied by the caller's injected identifier generator.
pub struct AnswerIds<'a> {
    pub evidence_id: &'a str,
    pub reservation_id: &'a str,
}

/// Validate against the sealed packet's question, then atomically persist the answer.
/// The outer immediate transaction is owned by the caller. On an error the savepoint
/// rolls back all writes made by this operation even if the caller commits later.
pub fn record_answer(
    tx: &Tx<'_>,
    decision: &Decision,
    ids: AnswerIds<'_>,
    options: &ValidatorOptions,
) -> Result<(), WorkStoreError> {
    let DecisionKind::Answer {
        handover_id,
        question_id,
        answer,
    } = &decision.kind
    else {
        return Err(WorkStoreError::Backend("answer decision required".into()));
    };
    if ids.evidence_id.is_empty() || ids.reservation_id.is_empty() || question_id.is_empty() {
        return Err(WorkStoreError::Backend(
            "answer identifiers must not be empty".into(),
        ));
    }
    let conn = tx.connection();
    let handover = load_verified(conn, handover_id.as_str())?
        .ok_or_else(|| WorkStoreError::Backend("handover not found".into()))?;
    if handover.status != "sealed" || handover.task_id != decision.task_id.as_str() {
        return Err(WorkStoreError::Backend(
            "handover is not available for this task".into(),
        ));
    }
    let questions: Vec<HandoverQuestion> =
        if let Some(questions) = handover.packet.properties.get("questions") {
            serde_json::from_value(questions.clone())
                .map_err(|error| WorkStoreError::InvalidAnswerSchema(error.to_string()))?
        } else {
            let question = handover
                .packet
                .properties
                .get("reason")
                .filter(|reason| {
                    reason.get("kind").and_then(Value::as_str) == Some("userInputRequired")
                })
                .and_then(|reason| reason.get("question"))
                .ok_or_else(|| {
                    WorkStoreError::InvalidAnswerSchema("handover questions are missing".into())
                })?;
            let id = question
                .get("id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| {
                    WorkStoreError::InvalidAnswerSchema("invalid question identifier".into())
                })?;
            let answer_schema = question
                .get("answerSchema")
                .filter(|value| !value.is_null())
                .cloned()
                .unwrap_or_else(|| json!({"type":"object"}));
            vec![HandoverQuestion {
                id: id.into(),
                answer_schema,
            }]
        };
    let mut matches = questions
        .iter()
        .filter(|question| question.id == *question_id);
    let question = matches
        .next()
        .ok_or_else(|| WorkStoreError::InvalidAnswerSchema("question not found".into()))?;
    if matches.next().is_some() {
        return Err(WorkStoreError::InvalidAnswerSchema(
            "duplicate question identifier".into(),
        ));
    }
    validate_handover_answer(&question.answer_schema, answer, options)?;
    let (payload, version): (String, i64) = conn
        .query_row(
            "SELECT payload_json, version FROM work_tasks WHERE id=?1 AND state='waiting'",
            params![decision.task_id.as_str()],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(backend)?
        .ok_or(WorkStoreError::VersionConflict)?;
    let mut task: Task = serde_json::from_str(&payload).map_err(backend)?;
    if task.id != decision.task_id
        || task.state != TaskState::Waiting
        || i64::try_from(task.version).ok() != Some(version)
    {
        return Err(WorkStoreError::VersionConflict);
    }
    task.version = task
        .version
        .checked_add(1)
        .ok_or(WorkStoreError::VersionConflict)?;
    task.state = TaskState::Scheduled;
    let task_payload = serde_json::to_string(&task).map_err(backend)?;
    let decision_payload = serde_json::to_string(decision).map_err(backend)?;
    let evidence = json!({"kind":"handoverAnswer", "handoverId": handover_id.as_str(), "questionId":question_id, "answer":answer, "decisionId":decision.id.as_str()}).to_string();
    let from_attempt = handover
        .packet
        .properties
        .get("fromAttemptId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .ok_or(WorkStoreError::VersionConflict)?;
    let from_session = handover
        .packet
        .properties
        .get("fromSessionId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .ok_or(WorkStoreError::VersionConflict)?;
    if handover.session_id.as_deref() != Some(from_session) {
        return Err(WorkStoreError::VersionConflict);
    }
    let reservation = json!({"kind":"takeover", "handoverId":handover_id.as_str(), "decisionId":decision.id.as_str(),
        "fromAttemptId":from_attempt, "fromSessionId":from_session,
        "handoverDigest":handover.packet.digest, "scheduledVersion":task.version}).to_string();
    conn.execute_batch("SAVEPOINT noko_work_answer")
        .map_err(backend)?;
    let result = (|| {
        conn.execute(
            "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                decision.id.as_str(),
                handover.task_id,
                handover.session_id,
                decision_payload
            ],
        )
        .map_err(backend)?;
        conn.execute(
            "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                ids.evidence_id,
                handover.task_id,
                handover.session_id,
                evidence
            ],
        )
        .map_err(backend)?;
        conn.execute("INSERT INTO work_pending_reservations(id,task_id,consumed,payload_json) VALUES(?1,?2,0,?3)", params![ids.reservation_id, handover.task_id, reservation]).map_err(backend)?;
        let changed = conn.execute("UPDATE work_tasks SET state='scheduled',version=version+1,payload_json=?1 WHERE id=?2 AND state='waiting' AND version=?3", params![task_payload, handover.task_id, version]).map_err(backend)?;
        if changed != 1 {
            return Err(WorkStoreError::VersionConflict);
        }
        Ok(())
    })();
    match result {
        Ok(()) => conn
            .execute_batch("RELEASE noko_work_answer")
            .map_err(backend),
        Err(error) => {
            conn.execute_batch("ROLLBACK TO noko_work_answer; RELEASE noko_work_answer")
                .map_err(backend)?;
            Err(error)
        }
    }
}

fn table_exists(conn: &Connection, name: &str) -> Result<bool, WorkStoreError> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        params![name],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )
    .map_err(backend)
}
