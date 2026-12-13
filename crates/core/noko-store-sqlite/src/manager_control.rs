//! Transactional primitives for manager message publication.
//!
//! Callers validate action and attachment authority before invoking these primitives.
//! A supplied manager session is claimed atomically by the first send.

use noko_session::{SessionId, SessionSnapshot, StoreError, WorkflowMessage};
use noko_sqlitex::turso::{OptionalExtension, params};
use serde_json::Value;

use crate::error::backend;
use crate::session::{SqliteStore, load_owned, save};

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS manager_sessions (
    session_id TEXT PRIMARY KEY,
    manager_session_id TEXT NOT NULL UNIQUE
);
CREATE TABLE IF NOT EXISTS manager_session_claims_v2 (
    session_id TEXT PRIMARY KEY,
    owner TEXT NOT NULL,
    manager_session_id TEXT NOT NULL,
    UNIQUE(owner, manager_session_id)
);
INSERT OR IGNORE INTO manager_session_claims_v2(session_id, owner, manager_session_id)
    SELECT m.session_id, o.owner, m.manager_session_id FROM manager_sessions m
    JOIN workflow_execution_owners o ON o.session_id=m.session_id;
CREATE TABLE IF NOT EXISTS manager_delivery_failures (
    session_id TEXT NOT NULL,
    communication_id TEXT NOT NULL,
    PRIMARY KEY(session_id, communication_id)
);
CREATE TABLE IF NOT EXISTS manager_messages (
    session_id TEXT NOT NULL,
    communication_id TEXT NOT NULL,
    message_json TEXT NOT NULL,
    PRIMARY KEY(session_id, communication_id)
);
CREATE TABLE IF NOT EXISTS manager_message_queue (
    session_id TEXT NOT NULL,
    communication_id TEXT NOT NULL,
    message_json TEXT NOT NULL,
    PRIMARY KEY(session_id, communication_id)
);
CREATE TABLE IF NOT EXISTS manager_idempotency (
    session_id TEXT NOT NULL,
    operation TEXT NOT NULL,
    receipt_key TEXT NOT NULL,
    request_json TEXT NOT NULL,
    communication_id TEXT NOT NULL,
    PRIMARY KEY(session_id, operation, receipt_key)
);
DROP TRIGGER IF EXISTS manager_control_delete;
CREATE TRIGGER manager_control_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN
    DELETE FROM manager_sessions WHERE session_id=OLD.session_id;
    DELETE FROM manager_session_claims_v2 WHERE session_id=OLD.session_id;
    DELETE FROM manager_delivery_failures WHERE session_id=OLD.session_id;
    DELETE FROM manager_messages WHERE session_id=OLD.session_id;
    DELETE FROM manager_message_queue WHERE session_id=OLD.session_id;
    DELETE FROM manager_idempotency WHERE session_id=OLD.session_id;
END;
";

/// A message and receipt bound to an owner-authorized execution.
pub struct ManagerPublication<'a> {
    pub owner: &'a str,
    pub workflow_id: &'a str,
    pub expected: &'a SessionSnapshot,
    pub operation: &'a str,
    /// Optional manager identity to claim or validate.
    pub manager_session_id: Option<&'a str>,
    pub idempotency_key: Option<&'a str>,
    /// Canonical request data, excluding generated identifiers and timestamps.
    pub request: &'a Value,
    pub message: &'a WorkflowMessage,
}

/// Outcome of an atomic publication or its matching durable replay.
#[derive(Debug, PartialEq, Eq)]
pub struct ManagerReceipt {
    pub communication_id: String,
    pub replayed: bool,
}

impl SqliteStore {
    /// Append a validated message and its receipt in the same immediate transaction.
    ///
    /// The snapshot comparison fences stale readers. Matching idempotent retries
    /// return the original receipt even if the snapshot has subsequently changed.
    pub fn publish_manager_message(
        &self,
        publication: &ManagerPublication<'_>,
    ) -> Result<ManagerReceipt, StoreError> {
        self.publish_manager_inner(publication, None, None)
    }

    /// Publish a monitor intervention only while its exact authority is active.
    pub fn publish_monitor_message(
        &self,
        publication: &ManagerPublication<'_>,
        epoch: i64,
    ) -> Result<ManagerReceipt, StoreError> {
        self.publish_manager_inner(publication, None, Some(epoch))
    }

    /// Re-enqueue a delivered message or a recorded failed delivery.
    pub fn requeue_manager_communication(
        &self,
        publication: &ManagerPublication<'_>,
        source_id: &str,
        failed: bool,
    ) -> Result<ManagerReceipt, StoreError> {
        self.publish_manager_inner(publication, Some((source_id, failed)), None)
    }

    fn publish_manager_inner(
        &self,
        publication: &ManagerPublication<'_>,
        source: Option<(&str, bool)>,
        monitor_epoch: Option<i64>,
    ) -> Result<ManagerReceipt, StoreError> {
        if publication.operation.is_empty() || publication.operation.len() > 128 {
            return Err(StoreError::InvalidId);
        }
        if publication
            .idempotency_key
            .is_some_and(|key| key.is_empty() || key.len() > 256)
        {
            return Err(StoreError::InvalidId);
        }
        let canonical_request = match source {
            Some((source_id, failed)) => serde_json::json!({
                "request": publication.request,
                "sourceId": source_id,
                "failed": failed,
            }),
            None => publication.request.clone(),
        };
        let request = noko_memory::digest::canonical_json(&canonical_request).map_err(backend)?;
        let id = &publication.expected.session_id;
        self.immediate_transaction(|tx| {
            if let Some(epoch) = monitor_epoch {
                let active: bool = tx.connection().query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_monitor_authority WHERE session_id=?1 AND epoch=?2 AND active=1)",
                    params![id.as_str(), epoch], |row| row.get::<_, i64>(0).map(|v| v != 0),
                ).map_err(backend)?;
                if !active { return Err(StoreError::InvocationConflict); }
            }
            let (_, mut snapshot) = load_owned(tx, id, publication.owner)?.ok_or(StoreError::NotFound)?;
            if snapshot.workflow_id.as_str() != publication.workflow_id {
                return Err(StoreError::NotFound);
            }
            // Requeue must never wake a terminal execution, including an
            // idempotent repeat of a previously successful replay or retry.
            if source.is_some() && snapshot.status.is_terminal() {
                return Err(StoreError::TerminalSnapshotConflict);
            }
            let mut new_claim = None;
            if let Some(manager_id) = publication.manager_session_id {
                if manager_id.is_empty() { return Err(StoreError::InvalidId); }
                let claim: Option<String> = tx.connection().query_row(
                    "SELECT manager_session_id FROM manager_session_claims_v2 WHERE session_id=?1",
                    params![id.as_str()], |row| row.get(0),
                ).optional().map_err(backend)?;
                if let Some(claim) = claim {
                    if claim != manager_id { return Err(backend("MANAGER_SESSION_MISMATCH")); }
                } else if source.is_some() {
                    return Err(backend("MANAGER_SESSION_MISMATCH"));
                } else {
                    new_claim = Some(manager_id);
                }
            }
            let key = publication.idempotency_key.map(|key| format!("key:{key}"))
                .unwrap_or_else(|| format!("message:{}", publication.message.communication_id.as_str()));
            let previous: Option<(Vec<u8>, String)> = tx.connection().query_row(
                "SELECT request_json, communication_id FROM manager_idempotency WHERE session_id=?1 AND operation=?2 AND receipt_key=?3",
                params![id.as_str(), publication.operation, key], |row| Ok((row.get(0)?, row.get(1)?)),
            ).optional().map_err(backend)?;
            if let Some((old_request, communication_id)) = previous {
                return if old_request == request {
                    Ok(ManagerReceipt { communication_id, replayed: true })
                } else {
                    Err(StoreError::InvocationConflict)
                };
            }
            if source.is_none() && snapshot.status.is_terminal() {
                return Err(StoreError::TerminalSnapshotConflict);
            }
            if let Some(manager_id) = new_claim {
                tx.connection().execute(
                    "INSERT INTO manager_session_claims_v2(session_id,owner,manager_session_id) VALUES (?1,?2,?3)",
                    params![id.as_str(), publication.owner, manager_id],
                ).map_err(backend)?;
            }
            if &snapshot != publication.expected || snapshot.messages.iter().any(|m| m.communication_id == publication.message.communication_id) {
                return Err(StoreError::InvocationConflict);
            }
            let queued = if monitor_epoch.is_some() {
                match crate::attempt_proof::require_settled(tx, id, publication.owner) {
                    Ok(()) => false,
                    Err(StoreError::InvocationConflict) => {
                        let unsettled: bool = tx.connection().query_row(
                            "SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0) AND NOT EXISTS(SELECT 1 FROM workflow_monitor_restarts WHERE session_id=?1)",
                            params![id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
                        ).map_err(backend)?;
                        if !unsettled { return Err(StoreError::InvocationConflict); }
                        true
                    },
                    Err(error) => return Err(error),
                }
            } else {
                crate::attempt_proof::require_settled(tx, id, publication.owner)?;
                false
            };
            let message = if let Some((source_id, failed)) = source {
                let original = snapshot.messages.iter().find(|m| m.communication_id.as_str() == source_id)
                    .ok_or(StoreError::NotFound)?;
                if failed {
                    let exists: bool = tx.connection().query_row(
                        "SELECT EXISTS(SELECT 1 FROM manager_delivery_failures WHERE session_id=?1 AND communication_id=?2)",
                        params![id.as_str(), source_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
                    ).map_err(backend)?;
                    if !exists { return Err(StoreError::NotFound); }
                    tx.connection().execute("DELETE FROM manager_delivery_failures WHERE session_id=?1 AND communication_id=?2", params![id.as_str(), source_id]).map_err(backend)?;
                } else if original.lifecycle_status != noko_session::MessageLifecycleStatus::Delivered {
                    return Err(StoreError::InvocationConflict);
                }
                let mut message = original.clone();
                message.communication_id = publication.message.communication_id.clone();
                message.created_order = publication.message.created_order;
                message.created_at = publication.message.created_at;
                message.lifecycle_status = noko_session::MessageLifecycleStatus::Delivered;
                message
            } else { publication.message.clone() };
            let message_json = serde_json::to_string(&message).map_err(backend)?;
            if queued {
                tx.connection().execute(
                    "INSERT INTO manager_message_queue(session_id, communication_id, message_json) VALUES (?1,?2,?3)",
                    params![id.as_str(), message.communication_id.as_str(), message_json],
                ).map_err(backend)?;
            } else {
                snapshot.messages.push(message.clone());
                save(tx, &snapshot)?;
            }
            let communication_id = publication.message.communication_id.as_str();
            tx.connection().execute(
                "INSERT INTO manager_messages(session_id, communication_id, message_json) VALUES (?1,?2,?3)",
                params![id.as_str(), communication_id, message_json],
            ).map_err(backend)?;
            tx.connection().execute(
                "INSERT INTO manager_idempotency(session_id,operation,receipt_key,request_json,communication_id) VALUES (?1,?2,?3,?4,?5)",
                params![id.as_str(), publication.operation, key, request, communication_id],
            ).map_err(backend)?;
            Ok(ManagerReceipt { communication_id: communication_id.into(), replayed: false })
        })
    }

    /// Atomically merge pending messages after the current attempt has settled.
    pub fn merge_monitor_queue(
        &self,
        snapshot: &mut SessionSnapshot,
        owner: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let (_, current) = load_owned(tx, &snapshot.session_id, owner)?.ok_or(StoreError::NotFound)?;
            let messages: Vec<String> = {
                let mut statement = tx.connection().prepare("SELECT message_json FROM manager_message_queue WHERE session_id=?1 ORDER BY rowid").map_err(backend)?;
                let rows = statement.query_map(params![snapshot.session_id.as_str()], |row| row.get(0)).map_err(backend)?;
                rows.collect::<Result<_, _>>().map_err(backend)?
            };
            if messages.is_empty() { return Ok(()); }
            crate::attempt_proof::require_settled(tx, &snapshot.session_id, owner)?;
            if current != *snapshot { return Err(StoreError::InvocationConflict); }
            let mut merged = snapshot.clone();
            let mut last_order = merged.messages.iter().map(|entry| entry.created_order).max().unwrap_or(0);
            for json in messages {
                let mut message: WorkflowMessage = serde_json::from_str(&json).map_err(backend)?;
                last_order = last_order.saturating_add(1);
                message.created_order = last_order;
                merged.messages.push(message);
            }
            save(tx, &merged)?;
            tx.connection().execute("DELETE FROM manager_message_queue WHERE session_id=?1", params![snapshot.session_id.as_str()]).map_err(backend)?;
            *snapshot = merged;
            Ok(())
        })
    }

    /// Look up the manager claim after checking execution ownership.
    pub fn manager_claim(&self, id: &SessionId, owner: &str) -> Result<Option<String>, StoreError> {
        self.transaction(|tx| {
            load_owned(tx, id, owner)?.ok_or(StoreError::NotFound)?;
            tx.connection()
                .query_row(
                    "SELECT manager_session_id FROM manager_session_claims_v2 WHERE session_id=?1",
                    params![id.as_str()],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)
        })
    }

    /// Find an owned execution by its claimed manager identity.
    pub fn manager_session(
        &self,
        manager_id: &str,
        owner: &str,
    ) -> Result<Option<SessionId>, StoreError> {
        self.transaction(|tx| {
            let id: Option<String> = tx
                .connection()
                .query_row(
                    "SELECT session_id FROM manager_session_claims_v2 WHERE manager_session_id=?1 AND owner=?2",
                    params![manager_id, owner],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)?;
            let Some(id) = id else {
                return Ok(None);
            };
            let id = SessionId::new(id).map_err(|_| StoreError::InvalidId)?;
            if load_owned(tx, &id, owner)?.is_none() {
                return Ok(None);
            }
            Ok(Some(id))
        })
    }

    /// Persist a retry source for a communication whose delivery failed.
    pub fn record_manager_delivery_failure(
        &self,
        id: &SessionId,
        owner: &str,
        communication_id: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let (_, snapshot) = load_owned(tx, id, owner)?.ok_or(StoreError::NotFound)?;
            if !snapshot.messages.iter().any(|message| message.communication_id.as_str() == communication_id) { return Err(StoreError::NotFound); }
            tx.connection().execute("INSERT OR IGNORE INTO manager_delivery_failures(session_id,communication_id) VALUES (?1,?2)", params![id.as_str(), communication_id]).map_err(backend)?;
            Ok(())
        })
    }

    /// Load the persisted manager messages only after owner authorization.
    pub fn manager_messages(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Vec<WorkflowMessage>, StoreError> {
        self.transaction(|tx| {
            load_owned(tx, id, owner)?.ok_or(StoreError::NotFound)?;
            let mut stmt = tx
                .connection()
                .prepare(
                    "SELECT message_json FROM manager_messages WHERE session_id=?1 ORDER BY rowid",
                )
                .map_err(backend)?;
            let rows = stmt
                .query_map(params![id.as_str()], |row| row.get::<_, String>(0))
                .map_err(backend)?;
            rows.map(|row| serde_json::from_str(&row.map_err(backend)?).map_err(backend))
                .collect()
        })
    }
}
