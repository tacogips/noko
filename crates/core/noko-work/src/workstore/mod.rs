//! Read-only admission and Phase 4A upgrade helpers for the unified runtime database.
pub mod cancel;
mod deliverable;
pub mod handover;
pub mod launch;
pub mod lease;
pub mod orphan;
pub mod report;
pub mod request;
pub mod takeover;
mod terminal_policy;
mod transition;
pub use transition::TransitionError;
pub mod schema;
use crate::error::WorkStoreError;
use noko_session::store::StoreError;
use noko_store_sqlite::schema::{ReadOnlyDatabase, open_strict_read_only};
use std::path::Path;

const GENERATION: i64 = 13;

/// Open an existing gen-13 database without creating files or modifying its schema.
/// Missing databases are reported as `None`.
pub fn open_read_only(root: &Path) -> Result<Option<ReadOnlyDatabase>, WorkStoreError> {
    if matches!(std::fs::symlink_metadata(root), Err(error) if error.kind() == std::io::ErrorKind::NotFound)
    {
        return Ok(None);
    }
    let db = match open_strict_read_only(root) {
        Ok(db) => db,
        Err(StoreError::NotFound) => return Ok(None),
        Err(error) => return Err(WorkStoreError::Backend(error.to_string())),
    };
    let generation: i64 = db
        .connection()
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| WorkStoreError::Backend(error.to_string()))?;
    if generation != GENERATION {
        return Err(WorkStoreError::IncompatibleSchemaGeneration {
            found: generation,
            expected: GENERATION,
            path: root.join("runtime-message-log.sqlite"),
        });
    }
    Ok(Some(db))
}

/// Query whether the session is registered in the Phase 4A attempt table.
/// Missing database or missing table returns `false` without creating either.
pub fn contains_attempt_session(root: &Path, session_id: &str) -> Result<bool, WorkStoreError> {
    let Some(db) = open_read_only(root)? else {
        return Ok(false);
    };
    let conn = db.connection();
    let exists: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_attempts')", [], |row| row.get(0))
        .map_err(|error| WorkStoreError::Backend(error.to_string()))?;
    if !exists {
        return Ok(false);
    }
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)",
        [session_id],
        |row| row.get(0),
    )
    .map_err(|error| WorkStoreError::Backend(error.to_string()))
}
