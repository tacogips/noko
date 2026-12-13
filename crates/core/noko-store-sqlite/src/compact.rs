//! Space estimation and guarded exclusive compaction for existing database files.
use noko_sqlitex::turso::{Connection, Database, OpenMode, SqliteOptions, SqlitexError};
use std::path::{Path, PathBuf};
use tokio_util::sync::CancellationToken;

/// Read page counts and page size without writing to the database.
pub fn page_stats(path: &Path) -> Result<(u64, u64, u64), String> {
    let options = SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        enable_foreign_keys: false,
        require_jsonb: false,
        wait_for_locks: false,
        nofollow: true,
        ..SqliteOptions::read_only_default()
    };
    let db = Database::open(
        path,
        OpenMode::StrictReadOnly,
        &options,
        CancellationToken::new(),
    )
    .map_err(|e| e.to_string())?;
    let read = |pragma: &str| -> Result<u64, String> {
        db.connection()
            .query_row(pragma, (), |row| row.get::<_, u32>(0))
            .map(u64::from)
            .map_err(|e| e.to_string())
    };
    Ok((
        read("PRAGMA page_count")?,
        read("PRAGMA freelist_count")?,
        read("PRAGMA page_size")?,
    ))
}

/// Options for an exclusive maintenance open that may run `VACUUM`.
#[must_use]
pub fn exclusive_options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: true,
        multiprocess_wal: false,
        enable_vacuum: true,
        wait_for_locks: false,
        require_jsonb: false,
        nofollow: true,
        max_supported_version: None,
        ..SqliteOptions::default()
    }
}

/// Open a database exclusively, failing closed while any peer holds it open.
///
/// Turso grants the exclusive lock only when no other connection, in this or
/// another process, holds the database (including multi-process WAL peers).
pub fn open_exclusive(path: &Path) -> Result<Database, SqlitexError> {
    if let Ok(meta) = std::fs::symlink_metadata(path) {
        use std::os::unix::fs::MetadataExt;
        if crate::schema::live::is_live((meta.dev(), meta.ino())) {
            return Err(SqlitexError::Locked);
        }
    }
    Database::open(
        path,
        OpenMode::ReadWriteExisting,
        &exclusive_options(),
        CancellationToken::new(),
    )
}

/// Path of the WAL sidecar of a database file.
#[must_use]
pub fn wal_path(path: &Path) -> PathBuf {
    let mut wal = path.as_os_str().to_owned();
    wal.push("-wal");
    PathBuf::from(wal)
}

/// Run `PRAGMA wal_checkpoint(TRUNCATE)` and verify it fully drained the WAL.
///
/// Requires `busy == 0`, `log == checkpointed`, and a zero-length (or absent) WAL.
pub fn checkpoint_truncate(conn: &Connection, path: &Path) -> Result<(), String> {
    let (busy, log, checkpointed): (i64, i64, i64) = conn
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .map_err(|e| e.to_string())?;
    let wal_len = match std::fs::symlink_metadata(wal_path(path)) {
        Ok(meta) => meta.len(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0,
        Err(error) => return Err(error.to_string()),
    };
    if busy != 0 || log != checkpointed || wal_len != 0 {
        return Err(format!(
            "WAL checkpoint incomplete: busy={busy} log={log} checkpointed={checkpointed} wal_len={wal_len}"
        ));
    }
    Ok(())
}

/// Whether the durable retention scrub marker table exists.
pub fn has_scrub_state(conn: &Connection) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='session_retention_scrub_state')",
        (),
        |row| row.get::<_, i64>(0),
    )
    .map(|found| found != 0)
    .map_err(|e| e.to_string())
}

/// Vacuum an existing database through an exclusive open.
///
/// Turso `0.8.4` cannot run `VACUUM` alongside multi-process WAL peers, so any
/// live peer fails closed with `vacuum refused: database is in use`, even when
/// `allow_live_vacuum` is set: the flag cannot bypass the exclusive lock. After
/// `VACUUM` the WAL is truncated and verified, and a pending retention scrub
/// marker is cleared because the rebuild physically erased deleted payloads.
pub fn vacuum(path: &Path, allow_live_vacuum: bool) -> Result<(), String> {
    let _ = allow_live_vacuum;
    let mut db = open_exclusive(path).map_err(|e| {
        if e.is_busy() {
            format!("vacuum refused: database is in use: {e}")
        } else {
            e.to_string()
        }
    })?;
    db.connection()
        .execute_batch("VACUUM")
        .map_err(|e| e.to_string())?;
    checkpoint_truncate(db.connection(), path)?;
    if has_scrub_state(db.connection())? {
        let tx = db
            .connection_mut()
            .transaction_with_behavior(noko_sqlitex::turso::TransactionBehavior::Immediate)
            .map_err(|e| e.to_string())?;
        tx.execute(
            "UPDATE session_retention_scrub_state SET pending = 0 WHERE id = 1",
            (),
        )
        .map_err(|e| e.to_string())?;
        tx.commit().map_err(|e| e.to_string())?;
        checkpoint_truncate(db.connection(), path)?;
    }
    Ok(())
}
