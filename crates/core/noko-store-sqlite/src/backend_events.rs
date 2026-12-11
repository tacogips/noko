//! Bounded, attempt-scoped backend event receipts.
use crate::Tx;
use noko_session::{ExecutionId, SessionId, StoreError};
use rusqlite::params;

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_backend_event_receipts (
 session_id TEXT NOT NULL, execution_id TEXT NOT NULL, seq INTEGER NOT NULL,
 event_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id, seq)
);
CREATE TRIGGER IF NOT EXISTS workflow_backend_event_receipt_delete
 AFTER DELETE ON workflow_runtime_snapshots BEGIN
 DELETE FROM workflow_backend_event_receipts WHERE session_id=OLD.session_id;
END;
";

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Append one receipt and retain the most recent `keep` receipts for the attempt.
pub fn append_backend_event_in(
    tx: &Tx<'_>,
    session: &SessionId,
    execution: &ExecutionId,
    event_json: &str,
    keep: usize,
) -> Result<u64, StoreError> {
    if event_json.len() > 4096 || keep == 0 {
        return Err(StoreError::InvalidId);
    }
    let conn = tx.connection();
    let seq: i64 = conn.query_row(
        "SELECT COALESCE(MAX(seq), 0) + 1 FROM workflow_backend_event_receipts WHERE session_id=?1 AND execution_id=?2",
        params![session.as_str(), execution.as_str()], |row| row.get(0),
    ).map_err(backend)?;
    conn.execute(
        "INSERT INTO workflow_backend_event_receipts (session_id, execution_id, seq, event_json) VALUES (?1, ?2, ?3, ?4)",
        params![session.as_str(), execution.as_str(), seq, event_json],
    ).map_err(backend)?;
    let keep = i64::try_from(keep).unwrap_or(i64::MAX);
    conn.execute(
        "DELETE FROM workflow_backend_event_receipts WHERE session_id=?1 AND execution_id=?2 AND seq <= ?3",
        params![session.as_str(), execution.as_str(), seq.saturating_sub(keep)],
    ).map_err(backend)?;
    u64::try_from(seq).map_err(backend)
}

/// Read retained receipts in sequence order.
pub fn recent_backend_events_in(
    tx: &Tx<'_>,
    session: &SessionId,
    execution: &ExecutionId,
) -> Result<Vec<serde_json::Value>, StoreError> {
    let mut stmt = tx.connection().prepare(
        "SELECT event_json FROM workflow_backend_event_receipts WHERE session_id=?1 AND execution_id=?2 ORDER BY seq",
    ).map_err(backend)?;
    let rows = stmt
        .query_map(params![session.as_str(), execution.as_str()], |row| {
            row.get::<_, String>(0)
        })
        .map_err(backend)?;
    rows.map(|row| serde_json::from_str(&row.map_err(backend)?).map_err(backend))
        .collect()
}
