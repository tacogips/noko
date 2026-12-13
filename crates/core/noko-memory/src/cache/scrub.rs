//! Two-stage crash-recoverable physical scrubbing of deleted cache payloads.
//!
//! Every transaction that deletes, expires, evicts, or replaces payload rows sets
//! the durable `cache_scrub_state.pending` marker before it commits. After the
//! commit, still under the coordination lock and the descriptor-bound IO:
//!
//! - **Stage A** runs `VACUUM` and a verified `wal_checkpoint(TRUNCATE)`; the
//!   marker stays set until both succeed.
//! - **Stage B** clears the marker in its own transaction and runs a second
//!   verified checkpoint, so the WAL ends empty.
//!
//! Admission repeats whichever stage an interrupted run left unfinished.
#![cfg(unix)]
use super::CacheError;
use super::bound_vfs::BoundIo;
use noko_sqlitex::turso::{Connection, SqlitexError, TransactionBehavior};

/// Observable scrub boundaries for crash and fault tests.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Point {
    /// The caller's transaction committed; no scrub step has run.
    AfterCommit,
    /// Stage A is about to run `VACUUM`.
    BeforeVacuum,
    /// Stage A is about to run its checkpoint.
    BeforeCheckpoint1,
    /// Stage B committed the cleared marker; its checkpoint has not run.
    AfterClear,
}

/// Test observer invoked at each scrub boundary.
#[cfg(test)]
type Hook = Box<dyn FnMut(Point)>;

#[cfg(test)]
thread_local! {
    static HOOK: std::cell::RefCell<Option<Hook>> = const { std::cell::RefCell::new(None) };
}

/// Install a hook observing every scrub boundary on this thread.
#[cfg(test)]
pub(super) fn set_hook(hook: Option<Hook>) {
    HOOK.with(|slot| *slot.borrow_mut() = hook);
}

/// Report a scrub boundary to the test hook, if any.
pub(super) fn reach(point: Point) {
    #[cfg(test)]
    HOOK.with(|slot| {
        if let Some(hook) = slot.borrow_mut().as_mut() {
            hook(point);
        }
    });
    #[cfg(not(test))]
    let _ = point;
}

/// Run `PRAGMA wal_checkpoint(TRUNCATE)` and return `(busy, log, checkpointed)`.
pub(super) fn checkpoint_truncate(conn: &Connection) -> Result<(i64, i64, i64), SqlitexError> {
    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |row| {
        Ok((row.get(0)?, row.get(1)?, row.get(2)?))
    })
}

/// Read the durable scrub marker.
pub(super) fn pending(conn: &Connection) -> Result<bool, CacheError> {
    let pending: i64 = conn.query_row(
        "SELECT pending FROM cache_scrub_state WHERE id=1",
        (),
        |row| row.get(0),
    )?;
    match pending {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(CacheError::ForeignDatabase),
    }
}

fn incomplete(stage: &str, detail: String) -> CacheError {
    CacheError::Io(std::io::Error::other(format!(
        "cache scrub {stage} incomplete: {detail}"
    )))
}

/// Checkpoint with `TRUNCATE` and prove the bound WAL is empty afterwards.
///
/// Turso reports a failed WAL truncation as a successful row with `busy = 1`, so
/// both the result row and the WAL length are checked.
pub(super) fn verified_checkpoint(
    conn: &Connection,
    io: &BoundIo,
    stage: &str,
) -> Result<(), CacheError> {
    let (busy, log, checkpointed) = checkpoint_truncate(conn)?;
    let wal_len = io.wal_len()?;
    if busy != 0 || log != checkpointed || wal_len != 0 {
        return Err(incomplete(
            stage,
            format!("busy={busy} log={log} checkpointed={checkpointed} wal_len={wal_len}"),
        ));
    }
    Ok(())
}

/// Run Stage A and Stage B for a set marker.
pub(super) fn scrub(conn: &mut Connection, io: &BoundIo) -> Result<(), CacheError> {
    reach(Point::BeforeVacuum);
    conn.execute_batch("VACUUM")?;
    reach(Point::BeforeCheckpoint1);
    verified_checkpoint(conn, io, "stage A checkpoint")?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if tx.execute("UPDATE cache_scrub_state SET pending=0 WHERE id=1", ())? != 1 {
        return Err(CacheError::ForeignDatabase);
    }
    tx.commit()?;
    reach(Point::AfterClear);
    verified_checkpoint(conn, io, "stage B checkpoint")
}

/// Finish any scrub or WAL finalization an earlier operation left incomplete.
pub(super) fn recover(conn: &mut Connection, io: &BoundIo) -> Result<(), CacheError> {
    if pending(conn)? {
        scrub(conn, io)
    } else if io.wal_len()? > 0 {
        verified_checkpoint(conn, io, "WAL finalization")
    } else {
        Ok(())
    }
}

#[cfg(test)]
#[path = "scrub/tests.rs"]
mod tests;
