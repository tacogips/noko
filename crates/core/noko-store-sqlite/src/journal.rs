//! Nested invocation journal operations within caller-owned transactions.
use crate::tx::Tx;
use noko_memory::digest::sha256_hex;
use noko_session::{
    model::{InvocationKey, NestedInvocation, NestedInvocationPhase, NestedReservation, SessionId},
    store::{NestedJournalUpdate, NestedPublicationCommit, StoreError},
};
use rusqlite::{OptionalExtension, params};

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_local_fanout_waves (
  parent_session_id TEXT NOT NULL, execution_id TEXT NOT NULL, group_id TEXT NOT NULL,
  snapshot_json TEXT NOT NULL, wave_json TEXT NOT NULL,
  PRIMARY KEY(parent_session_id, execution_id, group_id)
);
CREATE TRIGGER IF NOT EXISTS workflow_local_fanout_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_local_fanout_waves WHERE parent_session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_local_fanout_children (
  invocation_key TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL, initial_json TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS workflow_local_fanout_children_by_parent ON workflow_local_fanout_children(parent_session_id);
CREATE TRIGGER IF NOT EXISTS workflow_local_fanout_children_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_local_fanout_children WHERE parent_session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_local_fanout_child_claims (
  child_session_id TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL,
  parent_owner TEXT NOT NULL, parent_generation TEXT NOT NULL, parent_execution TEXT NOT NULL,
  child_generation TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS workflow_local_fanout_child_claims_by_parent ON workflow_local_fanout_child_claims(parent_session_id);
CREATE TRIGGER IF NOT EXISTS workflow_local_fanout_child_claims_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_local_fanout_child_claims WHERE child_session_id=OLD.session_id OR parent_session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_local_fanout_branches (
  invocation_key TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS workflow_local_fanout_branches_by_parent ON workflow_local_fanout_branches(parent_session_id);
CREATE TRIGGER IF NOT EXISTS workflow_local_fanout_branch_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_local_fanout_branches WHERE parent_session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_fanout_joins (
  workflow_id TEXT NOT NULL, parent_session_id TEXT NOT NULL, source_execution_id TEXT NOT NULL,
  group_id TEXT NOT NULL, wave_json TEXT NOT NULL, join_json TEXT,
  PRIMARY KEY(workflow_id, parent_session_id, source_execution_id, group_id)
);
CREATE INDEX IF NOT EXISTS workflow_fanout_joins_by_parent ON workflow_fanout_joins(parent_session_id);
CREATE TRIGGER IF NOT EXISTS workflow_fanout_join_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_fanout_joins WHERE parent_session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_nested_invocations (
  invocation_key TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL,
  child_session_id TEXT NOT NULL, entry_json TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS workflow_nested_invocations_by_parent ON workflow_nested_invocations(parent_session_id, invocation_key);
CREATE INDEX IF NOT EXISTS workflow_nested_invocations_by_child ON workflow_nested_invocations(child_session_id);
CREATE TABLE IF NOT EXISTS workflow_nested_invocation_refs (
  invocation_key TEXT NOT NULL, root_session_id TEXT NOT NULL,
  payload_sha256 TEXT NOT NULL, role TEXT NOT NULL,
  PRIMARY KEY(invocation_key, role)
);
CREATE INDEX IF NOT EXISTS workflow_nested_invocation_refs_by_payload ON workflow_nested_invocation_refs(root_session_id, payload_sha256);
";

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Return a persisted reservation if present.
pub fn load(tx: &Tx<'_>, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError> {
    let json: Option<String> = tx
        .connection()
        .query_row(
            "SELECT entry_json FROM workflow_nested_invocations WHERE invocation_key=?1",
            [&key.0],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?;
    json.map(|s| serde_json::from_str(&s).map_err(backend))
        .transpose()
}

/// Reserve an invocation exactly once; divergent replays fail closed.
pub fn reserve(tx: &Tx<'_>, request: &NestedReservation) -> Result<NestedInvocation, StoreError> {
    if request.key
        != InvocationKey::derive(
            &request.parent_session_id,
            &request.source_step_execution_id,
            &request.branch_id,
        )
    {
        return Err(StoreError::InvocationConflict);
    }
    if let Some(existing) = load(tx, &request.key)? {
        return if existing.reservation == *request {
            Ok(existing)
        } else {
            Err(StoreError::InvocationConflict)
        };
    }
    let entry = NestedInvocation {
        reservation: request.clone(),
        phase: NestedInvocationPhase::Prepared,
        recovery_reason: None,
        terminal_receipt_digest: None,
    };
    let json = serde_json::to_string(&entry).map_err(backend)?;
    tx.connection().execute(
        "INSERT INTO workflow_nested_invocations(invocation_key,parent_session_id,child_session_id,entry_json) VALUES (?1,?2,?3,?4)",
        params![request.key.0, request.parent_session_id.as_str(), request.child_session_id.as_str(), json],
    ).map_err(backend)?;
    Ok(entry)
}

/// Advance the journal monotonically; a delivered invocation cannot be fenced.
pub fn advance(
    tx: &Tx<'_>,
    key: &InvocationKey,
    phase: NestedInvocationPhase,
) -> Result<NestedInvocation, StoreError> {
    let mut entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.phase == NestedInvocationPhase::Delivered
        && phase == NestedInvocationPhase::RecoveryRequired
    {
        return Err(StoreError::InvocationConflict);
    }
    if entry.phase == NestedInvocationPhase::RecoveryRequired
        && phase != NestedInvocationPhase::RecoveryRequired
    {
        return Err(StoreError::InvocationConflict);
    }
    if phase > entry.phase {
        entry.phase = phase;
    }
    let json = serde_json::to_string(&entry).map_err(backend)?;
    tx.connection()
        .execute(
            "UPDATE workflow_nested_invocations SET entry_json=?1 WHERE invocation_key=?2",
            params![json, key.0],
        )
        .map_err(backend)?;
    Ok(entry)
}

/// Return the deterministic parent message identifier.
pub fn communication_id(key: &InvocationKey) -> Result<String, StoreError> {
    if key.0.len() != 64
        || !key
            .0
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err(StoreError::InvalidId);
    }
    Ok(format!("nested-{}", &key.0[..32]))
}

/// Verify immutable payload bytes before exposing them to callers.
pub fn verify_payload(bytes: &[u8], expected: &str) -> Result<(), StoreError> {
    if sha256_hex(bytes) == expected {
        Ok(())
    } else {
        Err(StoreError::DigestMismatch)
    }
}

/// Fence a child that requires recovery, unless delivery has already completed.
pub fn require_recovery(tx: &Tx<'_>, key: &InvocationKey) -> Result<NestedInvocation, StoreError> {
    advance(tx, key, NestedInvocationPhase::RecoveryRequired)
}

/// Reject execution after delivery or when fenced for recovery.
pub fn ensure_child_allowed(tx: &Tx<'_>, key: &InvocationKey) -> Result<(), StoreError> {
    let entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.is_fenced() || entry.phase == NestedInvocationPhase::Delivered {
        Err(StoreError::InvocationConflict)
    } else {
        Ok(())
    }
}

/// Deliver a deterministic parent message once, within the caller's transaction.
pub fn deliver(
    tx: &Tx<'_>,
    key: &InvocationKey,
    message: &noko_session::model::WorkflowMessage,
) -> Result<bool, StoreError> {
    let entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.is_fenced() {
        return Err(StoreError::InvocationConflict);
    }
    if message.communication_id.as_str() != communication_id(key)? {
        return Err(StoreError::InvocationConflict);
    }
    let mut parent = crate::session::load(tx, &entry.reservation.parent_session_id)?;
    if let Some(existing) = parent
        .messages
        .iter()
        .find(|m| m.communication_id == message.communication_id)
    {
        if existing != message {
            return Err(StoreError::InvocationConflict);
        }
        advance(tx, key, NestedInvocationPhase::Delivered)?;
        return Ok(false);
    }
    if entry.phase == NestedInvocationPhase::Delivered {
        return Err(StoreError::InvocationConflict);
    }
    parent.messages.push(message.clone());
    crate::session::save(tx, &parent)?;
    advance(tx, key, NestedInvocationPhase::Delivered)?;
    Ok(true)
}

/// Attach immutable content to an invocation under one of its supported roles.
pub fn attach(
    tx: &Tx<'_>,
    key: &InvocationKey,
    root: &noko_session::model::SessionId,
    role: &str,
    bytes: &[u8],
) -> Result<String, StoreError> {
    if !matches!(role, "reservation" | "terminal" | "callee") {
        return Err(StoreError::InvalidId);
    }
    if load(tx, key)?.is_none() {
        return Err(StoreError::NotFound);
    }
    let digest = sha256_hex(bytes);
    let previous: Option<(String, String)> = tx.connection().query_row("SELECT root_session_id,payload_sha256 FROM workflow_nested_invocation_refs WHERE invocation_key=?1 AND role=?2", params![key.0,role], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(backend)?;
    if let Some((old_root, old_digest)) = previous {
        if old_root != root.as_str() || old_digest != digest {
            return Err(StoreError::InvocationConflict);
        }
        return Ok(digest);
    }
    tx.connection()
        .execute(
            "INSERT OR IGNORE INTO workflow_runtime_payloads VALUES (?1,?2,?3)",
            params![root.as_str(), digest, bytes],
        )
        .map_err(backend)?;
    tx.connection()
        .execute(
            "INSERT INTO workflow_nested_invocation_refs VALUES (?1,?2,?3,?4)",
            params![key.0, root.as_str(), digest, role],
        )
        .map_err(backend)?;
    Ok(digest)
}

/// Hydrate a referenced payload only after verifying its digest.
pub fn hydrate(tx: &Tx<'_>, key: &InvocationKey, role: &str) -> Result<Vec<u8>, StoreError> {
    let (digest, bytes): (String, Vec<u8>) = tx.connection().query_row("SELECT r.payload_sha256,p.payload FROM workflow_nested_invocation_refs r JOIN workflow_runtime_payloads p ON p.root_session_id=r.root_session_id AND p.sha256=r.payload_sha256 WHERE r.invocation_key=?1 AND r.role=?2", params![key.0,role], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(backend)?.ok_or(StoreError::NotFound)?;
    verify_payload(&bytes, &digest)?;
    Ok(bytes)
}

/// List invocations in deterministic key order.
pub fn list_by_parent(
    tx: &Tx<'_>,
    parent: &SessionId,
) -> Result<Vec<NestedInvocation>, StoreError> {
    let mut stmt = tx.connection().prepare_cached("SELECT entry_json FROM workflow_nested_invocations WHERE parent_session_id=?1 ORDER BY invocation_key").map_err(backend)?;
    let rows = stmt
        .query_map([parent.as_str()], |row| row.get::<_, String>(0))
        .map_err(backend)?;
    rows.map(|row| serde_json::from_str(&row.map_err(backend)?).map_err(backend))
        .collect()
}

/// List distinct child session identifiers in deterministic order.
pub fn list_child_session_ids(
    tx: &Tx<'_>,
    parent: &SessionId,
) -> Result<Vec<SessionId>, StoreError> {
    let mut stmt = tx.connection().prepare_cached("SELECT DISTINCT child_session_id FROM workflow_nested_invocations WHERE parent_session_id=?1 ORDER BY child_session_id").map_err(backend)?;
    let rows = stmt
        .query_map([parent.as_str()], |row| row.get::<_, String>(0))
        .map_err(backend)?;
    rows.map(|row| SessionId::new(&row.map_err(backend)?).map_err(|_| StoreError::InvalidId))
        .collect()
}

fn save_entry(
    tx: &Tx<'_>,
    key: &InvocationKey,
    entry: &NestedInvocation,
) -> Result<(), StoreError> {
    let json = serde_json::to_string(entry).map_err(backend)?;
    tx.connection()
        .execute(
            "UPDATE workflow_nested_invocations SET entry_json=?1 WHERE invocation_key=?2",
            params![json, key.0],
        )
        .map_err(backend)?;
    Ok(())
}

/// Fence an invocation with an immutable recovery reason.
pub fn require_recovery_with_reason(
    tx: &Tx<'_>,
    key: &InvocationKey,
    reason: &str,
) -> Result<NestedInvocation, StoreError> {
    let mut entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.phase == NestedInvocationPhase::Delivered {
        return Err(StoreError::InvocationConflict);
    }
    if entry.phase == NestedInvocationPhase::RecoveryRequired {
        return if entry.recovery_reason.as_deref() == Some(reason) {
            Ok(entry)
        } else {
            Err(StoreError::InvocationConflict)
        };
    }
    if entry
        .recovery_reason
        .as_deref()
        .is_some_and(|old| old != reason)
    {
        return Err(StoreError::InvocationConflict);
    }
    entry.phase = NestedInvocationPhase::RecoveryRequired;
    entry.recovery_reason = Some(reason.to_owned());
    save_entry(tx, key, &entry)?;
    Ok(entry)
}

/// Atomically persist the terminal receipt and journal phase in the caller's transaction.
pub fn record_child_terminal(
    tx: &Tx<'_>,
    key: &InvocationKey,
    root: &SessionId,
    bytes: &[u8],
) -> Result<NestedInvocation, StoreError> {
    let mut entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.is_fenced() {
        return Err(StoreError::InvocationConflict);
    }
    let digest = sha256_hex(bytes);
    if entry
        .terminal_receipt_digest
        .as_ref()
        .is_some_and(|old| old != &digest)
    {
        return Err(StoreError::InvocationConflict);
    }
    let old: Option<(String, String)> = tx.connection().query_row("SELECT root_session_id,payload_sha256 FROM workflow_nested_invocation_refs WHERE invocation_key=?1 AND role='terminal'", [&key.0], |row| Ok((row.get(0)?, row.get(1)?))).optional().map_err(backend)?;
    if let Some((old_root, old_digest)) = old {
        if old_root != root.as_str() || old_digest != digest {
            return Err(StoreError::InvocationConflict);
        }
        if hydrate(tx, key, "terminal")? != bytes {
            return Err(StoreError::InvocationConflict);
        }
    } else if entry.terminal_receipt_digest.is_some()
        || entry.phase == NestedInvocationPhase::Delivered
    {
        return Err(StoreError::InvocationConflict);
    }
    attach(tx, key, root, "terminal", bytes)?;
    entry.terminal_receipt_digest = Some(digest);
    if entry.phase < NestedInvocationPhase::ChildTerminal {
        entry.phase = NestedInvocationPhase::ChildTerminal;
    }
    save_entry(tx, key, &entry)?;
    Ok(entry)
}

/// Commit a parent snapshot and its nested journal update together.
pub fn commit_nested_publication(
    tx: &Tx<'_>,
    commit: &NestedPublicationCommit,
) -> Result<bool, StoreError> {
    match &commit.update {
        NestedJournalUpdate::Reserve(request) => {
            if request.parent_session_id != commit.parent_snapshot.session_id {
                return Err(StoreError::InvocationConflict);
            }
            if load(tx, &request.key)?.is_some_and(|entry| entry.is_fenced()) {
                return Err(StoreError::InvocationConflict);
            }
            reserve(tx, request)?;
            crate::session::save(tx, &commit.parent_snapshot)?;
            Ok(true)
        }
        NestedJournalUpdate::Deliver { key, message } => {
            let entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
            if entry.is_fenced()
                || entry.reservation.parent_session_id != commit.parent_snapshot.session_id
                || message.communication_id != key.parent_communication_id()?
            {
                return Err(StoreError::InvocationConflict);
            }
            if commit.parent_snapshot.messages.iter().any(|existing| {
                existing.communication_id == message.communication_id && existing != message
            }) {
                return Err(StoreError::InvocationConflict);
            }
            let stored = match crate::session::load(tx, &commit.parent_snapshot.session_id) {
                Ok(parent) => Some(parent),
                Err(StoreError::NotFound) => None,
                Err(error) => return Err(error),
            };
            if let Some(old) = stored.as_ref().and_then(|parent| {
                parent
                    .messages
                    .iter()
                    .find(|m| m.communication_id == message.communication_id)
            }) {
                if old != message {
                    return Err(StoreError::InvocationConflict);
                }
                advance(tx, key, NestedInvocationPhase::Delivered)?;
                return Ok(false);
            }
            if entry.phase == NestedInvocationPhase::Delivered {
                return Err(StoreError::InvocationConflict);
            }
            let mut parent = commit.parent_snapshot.clone();
            if let Some(old) = parent
                .messages
                .iter()
                .find(|m| m.communication_id == message.communication_id)
            {
                if old != message {
                    return Err(StoreError::InvocationConflict);
                }
            } else {
                parent.messages.push(message.clone());
            }
            crate::session::save(tx, &parent)?;
            advance(tx, key, NestedInvocationPhase::Delivered)?;
            Ok(true)
        }
    }
}
