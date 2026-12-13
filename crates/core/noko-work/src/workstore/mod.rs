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
use noko_sqlitex::turso::params;
pub use transition::TransitionError;
pub mod schema;
pub mod start;
use crate::error::WorkStoreError;
use noko_session::store::StoreError;
use noko_store_sqlite::policy::CURRENT_GENERATION;
use noko_store_sqlite::schema::{
    ReadOnlyDatabase, open_db_file_strict_read_only, open_strict_read_only,
};
use std::path::Path;

fn require_work_generation(generation: i64, path: &Path) -> Result<(), WorkStoreError> {
    // Generations 14 and 15 add Git lineage and workflow catalog tables without changing Work tables.
    if matches!(generation, 13 | 14) || generation == i64::from(CURRENT_GENERATION) {
        return Ok(());
    }
    Err(WorkStoreError::IncompatibleSchemaGeneration {
        found: generation,
        expected: i64::from(CURRENT_GENERATION),
        path: path.to_path_buf(),
    })
}

/// Open an existing compatible database file without creating files or modifying its schema.
/// Missing databases are reported as `None`.
pub fn open_read_only_db_file(db_path: &Path) -> Result<Option<ReadOnlyDatabase>, WorkStoreError> {
    let db = match open_db_file_strict_read_only(db_path) {
        Ok(db) => db,
        Err(StoreError::NotFound) => return Ok(None),
        Err(error) => return Err(WorkStoreError::Backend(error.to_string())),
    };
    let generation: i64 = db
        .connection()
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(|error| WorkStoreError::Backend(error.to_string()))?;
    require_work_generation(generation, db_path)?;
    Ok(Some(db))
}

/// Open an existing compatible database without creating files or modifying its schema.
/// Missing databases are reported as `None`.
pub fn open_read_only(root: &Path) -> Result<Option<ReadOnlyDatabase>, WorkStoreError> {
    let meta = match std::fs::symlink_metadata(root) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(WorkStoreError::Backend(error.to_string())),
    };
    if meta.file_type().is_file() {
        return open_read_only_db_file(root);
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
    require_work_generation(generation, &root.join("runtime-message-log.sqlite"))?;
    Ok(Some(db))
}

/// Query whether the session is registered in the Phase 4A attempt table.
/// Missing database or missing table returns `false` without creating either.
pub fn contains_attempt_session(root: &Path, session_id: &str) -> Result<bool, WorkStoreError> {
    let Some(db) = open_read_only(root)? else {
        return Ok(false);
    };
    let conn = db.connection();
    let exists: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_attempts')", [], |row| row.get::<_, i64>(0).map(|v| v != 0))
        .map_err(|error| WorkStoreError::Backend(error.to_string()))?;
    if !exists {
        return Ok(false);
    }
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)",
        params![session_id],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )
    .map_err(|error| WorkStoreError::Backend(error.to_string()))
}
