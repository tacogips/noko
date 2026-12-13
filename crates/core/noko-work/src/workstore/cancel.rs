//! Transactional cancellation compatibility flags.
use crate::error::{WorkStoreError, backend};
use noko_sqlitex::turso::OptionalExtension;
use noko_sqlitex::turso::params;
use noko_store_sqlite::Tx;
use std::path::Path;

/// Supported cancellation operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CancellationKind {
    Cancel,
    Stop,
    Reject,
    Rerun,
    Recover,
    Handover,
}
impl CancellationKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Cancel => "cancel",
            Self::Stop => "stop",
            Self::Reject => "reject",
            Self::Rerun => "rerun",
            Self::Recover => "recover",
            Self::Handover => "handover",
        }
    }
}

/// The persisted Phase 4A cancellation flags.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CancellationFlags {
    pub pending: bool,
    pub pending_handover: bool,
}

/// Read cancellation flags without creating the database, schema, or sidecars.
pub fn attempt_cancellation(
    root: &Path,
    session_id: &str,
) -> Result<Option<CancellationFlags>, WorkStoreError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(None);
    };
    let conn = db.connection();
    let exists: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_cancellations')",
        [], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !exists {
        return Ok(None);
    }
    conn.query_row(
        "SELECT pending, pending_handover FROM work_cancellations WHERE session_id=?1",
        params![session_id],
        |row| {
            Ok(CancellationFlags {
                pending: row.get::<_, i64>(0).map(|v| v != 0)?,
                pending_handover: row.get::<_, i64>(1).map(|v| v != 0)?,
            })
        },
    )
    .optional()
    .map_err(backend)
}

/// Record a pending cancellation in the caller's transaction.
/// Both Phase 4A compatibility flags are written together.
pub fn request(
    tx: &Tx<'_>,
    session_id: &str,
    kind: CancellationKind,
) -> Result<(), WorkStoreError> {
    let conn = tx.connection();
    let exists: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)",
            params![session_id],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    if !exists {
        return Err(WorkStoreError::Backend("attempt not found".into()));
    }
    let changed = conn.execute("INSERT INTO work_cancellations(session_id,pending,pending_handover,cancellation_kind) VALUES(?1,1,?2,?3) ON CONFLICT(session_id) DO UPDATE SET pending=1,pending_handover=excluded.pending_handover,cancellation_kind=excluded.cancellation_kind WHERE work_cancellations.pending=0 AND work_cancellations.pending_handover=0", noko_sqlitex::turso::params![session_id, kind == CancellationKind::Handover, kind.as_str()]).map_err(backend)?;
    if changed != 1 {
        return Err(WorkStoreError::CancellationPending);
    }
    Ok(())
}

/// Clear compatibility flags after the caller has completed cancellation settlement.
pub fn acknowledge(tx: &Tx<'_>, session_id: &str) -> Result<(), WorkStoreError> {
    let changed = tx.connection().execute("UPDATE work_cancellations SET pending=0,pending_handover=0 WHERE session_id=?1 AND pending=1", params![session_id]).map_err(backend)?;
    if changed != 1 {
        return Err(WorkStoreError::Backend("no pending cancellation".into()));
    }
    Ok(())
}
