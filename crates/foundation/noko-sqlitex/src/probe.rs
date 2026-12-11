use crate::SqlitexError;
use rusqlite::Connection;
use std::sync::atomic::{AtomicU8, Ordering};

static VERIFIED: AtomicU8 = AtomicU8::new(0);
const JSONB: u8 = 1;
const FTS5: u8 = 2;
const GENERATED: u8 = 4;

/// Verifies requested features, caching successful checks for the bundled SQLite library.
pub fn verify_features(conn: &Connection, jsonb: bool, fts5: bool) -> Result<(), SqlitexError> {
    if !jsonb && !fts5 {
        return Ok(());
    }
    let needed = (if jsonb { JSONB } else { 0 }) | (if fts5 { FTS5 } else { 0 }) | GENERATED;
    if VERIFIED.load(Ordering::Acquire) & needed == needed {
        return Ok(());
    }
    probe_features(conn, jsonb, fts5)?;
    VERIFIED.fetch_or(needed, Ordering::Release);
    Ok(())
}

pub fn probe_features(conn: &Connection, jsonb: bool, fts5: bool) -> Result<(), SqlitexError> {
    if !jsonb && !fts5 {
        return Ok(());
    }
    if jsonb {
        conn.query_row("SELECT jsonb('{\"a\":1}')", [], |_| Ok(()))
            .map_err(|e| probe_error(e, "jsonb"))?;
    }
    if fts5 {
        conn.execute_batch("CREATE VIRTUAL TABLE temp._noko_fts_probe USING fts5(x, tokenize='trigram'); DROP TABLE temp._noko_fts_probe;").map_err(|e| probe_error(e, "fts5 trigram"))?;
    }
    conn.execute_batch("CREATE TEMP TABLE _noko_gen_probe(a INT, b INT GENERATED ALWAYS AS (a+1) STORED); DROP TABLE temp._noko_gen_probe;").map_err(|e| probe_error(e, "generated columns"))?;
    Ok(())
}
pub fn probe_wal(conn: &Connection) -> Result<(), SqlitexError> {
    let mode: String = conn
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .map_err(|e| probe_error(e, "wal"))?;
    if mode.eq_ignore_ascii_case("wal") {
        Ok(())
    } else {
        Err(SqlitexError::MissingFeature("wal"))
    }
}

fn probe_error(error: rusqlite::Error, feature: &'static str) -> SqlitexError {
    match &error {
        rusqlite::Error::SqliteFailure(e, _)
            if matches!(
                e.code,
                rusqlite::ErrorCode::OperationInterrupted
                    | rusqlite::ErrorCode::DatabaseBusy
                    | rusqlite::ErrorCode::DatabaseLocked
                    | rusqlite::ErrorCode::ReadOnly
                    | rusqlite::ErrorCode::CannotOpen
                    | rusqlite::ErrorCode::SystemIoFailure
                    | rusqlite::ErrorCode::PermissionDenied
            ) =>
        {
            error.into()
        }
        _ => SqlitexError::MissingFeature(feature),
    }
}
