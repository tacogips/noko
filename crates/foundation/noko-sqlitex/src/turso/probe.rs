//! Feature checks for the pinned Turso engine.
use std::sync::atomic::{AtomicU8, Ordering};

use super::{Connection, SqlitexError};

static VERIFIED: AtomicU8 = AtomicU8::new(0);
const JSONB: u8 = 1;

/// Verify JSONB once per process when requested.
pub fn verify_features(conn: &Connection, jsonb: bool) -> Result<(), SqlitexError> {
    if !jsonb || VERIFIED.load(Ordering::Acquire) & JSONB != 0 {
        return Ok(());
    }
    probe_features(conn, true)?;
    VERIFIED.fetch_or(JSONB, Ordering::Release);
    Ok(())
}

/// Check JSONB without modifying the database or creating temporary tables.
pub fn probe_features(conn: &Connection, jsonb: bool) -> Result<(), SqlitexError> {
    if !jsonb {
        return Ok(());
    }
    conn.query_row("SELECT jsonb('{\"a\":1}')", [], |_| Ok(()))
        .map_err(|error| probe_error(error, "jsonb"))
}

/// Verify that the current database uses WAL journaling.
pub fn probe_wal(conn: &Connection) -> Result<(), SqlitexError> {
    let mode: String = conn
        .query_row("PRAGMA journal_mode", [], |row| row.get(0))
        .map_err(|error| probe_error(error, "wal"))?;
    if mode.eq_ignore_ascii_case("wal") {
        Ok(())
    } else {
        Err(SqlitexError::MissingFeature("wal"))
    }
}

fn probe_error(error: SqlitexError, feature: &'static str) -> SqlitexError {
    match error {
        SqlitexError::Driver(_) | SqlitexError::InvalidQuery(_) | SqlitexError::QueryReturnedNoRows => {
            SqlitexError::MissingFeature(feature)
        }
        other => other,
    }
}
