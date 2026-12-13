//! Durable, non-silent physical scrubbing of deleted retention payloads.
//!
//! Turso ignores `PRAGMA secure_delete` and cannot run incremental vacuum, so
//! deleted payload bytes stay in free pages and WAL frames until an exclusive
//! `VACUUM` plus verified `wal_checkpoint(TRUNCATE)` rewrites the file
//! (`D41-RETENTION-SCRUB`). Every payload-removing transaction marks
//! `session_retention_scrub_state.pending = 1` before it commits; only a
//! completed quiescent scrub clears it. Ordinary WAL traffic with
//! `pending == 0` is never reported as pending erasure (`D41-RETENTION-SCRUB-STATE`).
use noko_sqlitex::turso::{
    Connection, Database, OpenMode, SqliteOptions, SqlitexError, TransactionBehavior,
};
use noko_store_sqlite::compact::{checkpoint_truncate, has_scrub_state, open_exclusive};
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// Durable scrub marker; at most one row (`id = 1`).
pub const SCRUB_STATE_SCHEMA: &str = "CREATE TABLE IF NOT EXISTS session_retention_scrub_state (id INTEGER PRIMARY KEY CHECK (id = 1), pending INTEGER NOT NULL CHECK (pending IN (0, 1)))";

/// Failure while finalizing a physical scrub.
#[derive(Debug, thiserror::Error)]
pub enum ScrubError {
    #[error(transparent)]
    Sqlite(#[from] SqlitexError),
    #[error("physical scrub failed: {0}")]
    Incomplete(String),
}

/// Mark physical erasure pending inside the caller's payload-removing transaction.
///
/// Replacement is an explicit `UPDATE` followed by an `INSERT` of the single
/// row, so the marker commits atomically with the deletion it covers.
pub fn mark_pending(conn: &Connection) -> Result<(), SqlitexError> {
    if conn.is_autocommit() {
        return Err(SqlitexError::InvalidQuery(
            "scrub marker requires the deleting transaction".into(),
        ));
    }
    conn.execute_batch(SCRUB_STATE_SCHEMA)?;
    let updated = conn.execute(
        "UPDATE session_retention_scrub_state SET pending = 1 WHERE id = 1",
        (),
    )?;
    if updated == 0 {
        conn.execute(
            "INSERT INTO session_retention_scrub_state(id, pending) VALUES (1, 1)",
            (),
        )?;
    }
    Ok(())
}

fn read_only_options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        enable_foreign_keys: false,
        require_jsonb: false,
        wait_for_locks: false,
        ..SqliteOptions::read_only_default()
    }
}

/// Whether durable physical erasure is pending, read without any write.
///
/// An absent database or marker table reads as `false`.
pub fn read_pending(database: &Path) -> Result<bool, SqlitexError> {
    if !database.try_exists()? {
        return Ok(false);
    }
    let db = Database::open(
        database,
        OpenMode::StrictReadOnly,
        &read_only_options(),
        CancellationToken::new(),
    )?;
    pending_in(db.connection())
}

fn pending_in(conn: &Connection) -> Result<bool, SqlitexError> {
    let exists = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='session_retention_scrub_state')",
        (),
        |row| row.get::<_, i64>(0),
    )? != 0;
    if !exists {
        return Ok(false);
    }
    Ok(conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM session_retention_scrub_state WHERE id = 1 AND pending = 1)",
        (),
        |row| row.get::<_, i64>(0),
    )? != 0)
}

/// Bound WAL growth without contending for an exclusive lock.
fn passive_checkpoint(database: &Path) -> Result<(), SqlitexError> {
    let db = noko_store_sqlite::schema::open_live_writable(database)?;
    match db
        .connection()
        .query_row("PRAGMA wal_checkpoint(PASSIVE)", (), |row| {
            row.get::<_, i64>(0)
        }) {
        Ok(_) => Ok(()),
        Err(error) if error.is_busy() => Ok(()),
        Err(error) => Err(error),
    }
}

/// Finalize physical erasure after every retention handle and guard dropped.
///
/// Returns whether durable erasure remains pending (`physical_scrub_pending`).
/// State A (`pending == 0` and no deletion this run) only runs a passive
/// checkpoint. State B (`pending == 1`) needs an exclusive open: when quiescent,
/// Stage A runs `VACUUM` plus a verified `TRUNCATE` checkpoint (any failure
/// keeps `pending = 1` and returns `Err`), then Stage B clears the marker and
/// truncates again. A live peer leaves the durable marker set and reports it.
pub fn finalize_physical_scrub(database: &Path, deleted_in_run: bool) -> Result<bool, ScrubError> {
    if !database.try_exists().map_err(SqlitexError::from)? {
        return Ok(false);
    }
    if !read_pending(database)? && !deleted_in_run {
        passive_checkpoint(database)?;
        return Ok(false);
    }
    let mut db = match open_exclusive(database) {
        Ok(db) => db,
        Err(error) if error.is_busy() => {
            passive_checkpoint(database)?;
            return Ok(true);
        }
        Err(error) => return Err(error.into()),
    };
    db.connection().execute_batch("VACUUM")?;
    checkpoint_truncate(db.connection(), database).map_err(ScrubError::Incomplete)?;
    if has_scrub_state(db.connection()).map_err(ScrubError::Incomplete)? {
        let tx = db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "UPDATE session_retention_scrub_state SET pending = 0 WHERE id = 1",
            (),
        )?;
        tx.commit()?;
        checkpoint_truncate(db.connection(), database).map_err(ScrubError::Incomplete)?;
    }
    Ok(false)
}
