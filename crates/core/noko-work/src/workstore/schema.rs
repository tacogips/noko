//! Additive upgrade of Phase 4A attempt metadata.
use crate::error::{WorkStoreError, backend};
use noko_store_sqlite::Tx;
use std::collections::BTreeSet;
use std::path::Path;

/// Add attempt metadata inside the caller's transaction, preserving legacy rows.
/// This is only the Phase 4A stub upgrade, not full work-store initialization.
pub fn upgrade_phase4a_attempts(tx: &Tx<'_>, database_path: &Path) -> Result<(), WorkStoreError> {
    let conn = tx.connection();
    let generation: i64 = conn
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(backend)?;
    super::require_work_generation(generation, database_path)?;
    let mut statement = conn
        .prepare("PRAGMA table_info(work_attempts)")
        .map_err(backend)?;
    let names = statement
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(backend)?
        .collect::<Result<BTreeSet<_>, _>>()
        .map_err(backend)?;
    drop(statement);
    if !names.contains("session_id") {
        return Err(WorkStoreError::Backend(
            "missing Phase 4A work_attempts session_id".into(),
        ));
    }
    for (name, declaration) in [
        ("attempt_id", "TEXT"),
        ("task_id", "TEXT"),
        ("state", "TEXT"),
        ("generation", "INTEGER"),
        ("launch_phase", "TEXT"),
        ("launch_token_digest", "TEXT"),
        ("authorized_at", "TEXT"),
        ("node_started_at", "TEXT"),
        ("payload_json", "TEXT"),
        ("superseded_by_fence", "INTEGER"),
    ] {
        if !names.contains(name) {
            conn.execute_batch(&format!(
                "ALTER TABLE work_attempts ADD COLUMN {name} {declaration}"
            ))
            .map_err(backend)?;
        }
    }
    conn.execute_batch("CREATE UNIQUE INDEX IF NOT EXISTS work_attempts_attempt_id ON work_attempts(attempt_id) WHERE attempt_id IS NOT NULL;\nCREATE UNIQUE INDEX IF NOT EXISTS one_live_per_task ON work_attempts(task_id) WHERE state IN ('prepared','running');")
        .map_err(backend)?;
    Ok(())
}

/// Initialize work tables in a caller-owned immediate transaction.
///
/// Existing Phase 4A rows are preserved. A caller must roll back the transaction
/// if this function returns an error; this does not change `user_version`.
pub fn initialize(tx: &Tx<'_>, database_path: &Path) -> Result<(), WorkStoreError> {
    upgrade_phase4a_attempts(tx, database_path)?;
    let conn = tx.connection();
    let mut statement = conn
        .prepare("PRAGMA table_info(work_cancellations)")
        .map_err(backend)?;
    let columns = statement
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(backend)?
        .collect::<Result<BTreeSet<_>, _>>()
        .map_err(backend)?;
    drop(statement);
    if !["session_id", "pending", "pending_handover"]
        .iter()
        .all(|name| columns.contains(*name))
    {
        return Err(WorkStoreError::Backend(
            "incompatible Phase 4A work_cancellations schema".into(),
        ));
    }
    if !columns.contains("cancellation_kind") {
        conn.execute_batch("ALTER TABLE work_cancellations ADD COLUMN cancellation_kind TEXT")
            .map_err(backend)?;
    }
    conn.execute_batch(WORK_SCHEMA).map_err(backend)?;
    Ok(())
}

const WORK_SCHEMA: &str = r"
CREATE TABLE IF NOT EXISTS work_intents (id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_tasks (id TEXT PRIMARY KEY, intent_id TEXT NOT NULL REFERENCES work_intents(id), version INTEGER NOT NULL, fence INTEGER NOT NULL, state TEXT NOT NULL, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_leases (session_id TEXT PRIMARY KEY REFERENCES work_attempts(session_id) ON DELETE CASCADE, fence INTEGER NOT NULL, state TEXT NOT NULL, credential_digest TEXT, expires_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_pending_reservations (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), consumed INTEGER NOT NULL DEFAULT 0, payload_json TEXT NOT NULL);
CREATE UNIQUE INDEX IF NOT EXISTS one_unconsumed_task ON work_pending_reservations(task_id) WHERE consumed = 0;
CREATE TABLE IF NOT EXISTS work_decisions (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_decision_applications (decision_id TEXT PRIMARY KEY REFERENCES work_decisions(id), payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_evidence (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_findings (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_hosts (id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_handovers (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL, digest TEXT NOT NULL, status TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS work_decisions_task_session ON work_decisions(task_id, session_id);
CREATE INDEX IF NOT EXISTS work_evidence_task_session ON work_evidence(task_id, session_id);
CREATE INDEX IF NOT EXISTS work_findings_task_session ON work_findings(task_id, session_id);
CREATE INDEX IF NOT EXISTS work_handovers_task ON work_handovers(task_id);
CREATE TABLE IF NOT EXISTS work_handover_requests (id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES work_attempts(session_id) ON DELETE CASCADE, consumed INTEGER NOT NULL DEFAULT 0, payload_json TEXT NOT NULL);
CREATE UNIQUE INDEX IF NOT EXISTS one_unconsumed_handover_request ON work_handover_requests(session_id) WHERE consumed = 0;
";
