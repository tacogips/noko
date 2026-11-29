//! Handover reads and atomic answer persistence.
use std::path::Path;

use noko_store_sqlite::Tx;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::enums::TaskState;
use crate::error::WorkStoreError;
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

fn load_verified(conn: &Connection, id: &str) -> Result<Option<StoredHandover>, WorkStoreError> {
    let row: Option<(String, Option<String>, String, String, String)> = conn
        .query_row(
            "SELECT task_id, session_id, status, json(payload_json), digest FROM work_handovers WHERE id=?1",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
        )
        .optional()
        .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    let Some((task_id, session_id, status, payload, digest)) = row else {
        return Ok(None);
    };
    let packet: HandoverPacket =
        serde_json::from_str(&payload).map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    let actual = packet
        .canonical_digest()
        .map_err(|_| WorkStoreError::HandoverDigestMismatch)?;
    if packet.digest != digest || actual != digest {
        return Err(WorkStoreError::HandoverDigestMismatch);
    }
    Ok(Some(StoredHandover {
        task_id,
        session_id,
        status,
        packet,
    }))
}

/// Read the newest typed answer without creating the store or searching decision reasons.
pub fn latest_answer(
    root: &Path,
    handover_id: &str,
    question_id: &str,
) -> Result<Option<Value>, WorkStoreError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(None);
    };
    let conn = db.connection();
    if !table_exists(conn, "work_decisions")? {
        return Ok(None);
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
            && id.as_str() == handover_id
            && question == question_id
        {
            return Ok(Some(answer));
        }
    }
    Ok(None)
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
    let questions: Vec<HandoverQuestion> = serde_json::from_value(
        handover
            .packet
            .properties
            .get("questions")
            .cloned()
            .ok_or_else(|| {
                WorkStoreError::InvalidAnswerSchema("handover questions are missing".into())
            })?,
    )
    .map_err(|error| WorkStoreError::InvalidAnswerSchema(error.to_string()))?;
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
            [decision.task_id.as_str()],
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
    let reservation = json!({"kind":"takeover", "handoverId":handover_id.as_str(), "decisionId":decision.id.as_str()}).to_string();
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
        [name],
        |row| row.get(0),
    )
    .map_err(backend)
}

fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}
