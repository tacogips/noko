//! Nested invocation journal operations within caller-owned transactions.
use crate::tx::Tx;
use noko_memory::digest::sha256_hex;
use noko_session::{
    model::{InvocationKey, NestedInvocation, NestedInvocationPhase, NestedReservation},
    store::StoreError,
};
use rusqlite::{OptionalExtension, params};

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_nested_invocations (
  invocation_key TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL,
  child_session_id TEXT NOT NULL, entry_json TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS workflow_nested_invocation_refs (
  invocation_key TEXT NOT NULL, root_session_id TEXT NOT NULL,
  payload_sha256 TEXT NOT NULL, role TEXT NOT NULL,
  PRIMARY KEY(invocation_key, role)
);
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

/// Reject execution for an invocation fenced for recovery.
pub fn ensure_child_allowed(tx: &Tx<'_>, key: &InvocationKey) -> Result<(), StoreError> {
    let entry = load(tx, key)?.ok_or(StoreError::NotFound)?;
    if entry.phase == NestedInvocationPhase::RecoveryRequired {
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
    if entry.phase == NestedInvocationPhase::RecoveryRequired {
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
