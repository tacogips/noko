//! Event-driven cancellation for a SQLite connection, without threads or polling.
//!
//! Two cooperating mechanisms are installed:
//!
//! * A [`Waker`] registered directly on the [`CancellationToken`]. The thread
//!   that calls `cancel()` runs it, once, and it interrupts the in-flight
//!   statement. No async runtime is involved, so a runtime blocked inside a
//!   synchronous SQLite call cannot starve it.
//! * A progress handler. `sqlite3_interrupt` does not affect statements that
//!   start after it, so SQLite itself consults the token while running a
//!   statement. This also closes the check-then-start race.
//!
//! [`CancelWatcher::hold`] silences both while a transaction is finishing.

use rusqlite::{Connection, InterruptHandle};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError, TryLockError,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Wake, Waker},
};
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};

/// Virtual machine instructions between token checks. This only sets how often
/// the token is consulted. It does not protect `COMMIT` or `ROLLBACK`, whose
/// commit-time work (such as deferred page flushes) can run longer; the gate does that.
const PROGRESS_OPS: i32 = 1_000;

struct InterruptTarget {
    handle: InterruptHandle,
    /// Held while the owner commits or rolls back. Excludes the waker.
    gate: Mutex<()>,
}

impl InterruptTarget {
    fn interrupt_unless_gated(&self) {
        // Never block the cancelling thread. A held gate means the connection is
        // finishing a transaction, which must not be interrupted.
        let _gate = match self.gate.try_lock() {
            Ok(gate) => gate,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return,
        };
        self.handle.interrupt();
    }
}

impl Wake for InterruptTarget {
    fn wake(self: Arc<Self>) {
        self.interrupt_unless_gated();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.interrupt_unless_gated();
    }
}

/// Cancellation registration owned by a database. Dropping it unregisters the
/// waker and releases the interrupt handle.
pub(crate) struct CancelWatcher {
    _registration: Pin<Box<WaitForCancellationFutureOwned>>,
    target: Arc<InterruptTarget>,
    /// Set while the gate is held, so the progress handler lets statements run.
    held: Arc<AtomicBool>,
}

/// Suppresses cancellation of the connection until dropped.
#[must_use = "cancellation is only suppressed while the guard is alive"]
pub(crate) struct HoldGuard<'a> {
    held: &'a AtomicBool,
    // Released after `drop` has cleared `held`.
    _gate: MutexGuard<'a, ()>,
}

impl Drop for HoldGuard<'_> {
    fn drop(&mut self) {
        self.held.store(false, Ordering::Release);
    }
}

impl CancelWatcher {
    pub(crate) fn install(
        conn: &mut Connection,
        cancel: &CancellationToken,
    ) -> rusqlite::Result<Self> {
        let held = Arc::new(AtomicBool::new(false));
        let progress_held = Arc::clone(&held);
        let progress_cancel = cancel.clone();
        conn.progress_handler(
            PROGRESS_OPS,
            Some(move || !progress_held.load(Ordering::Acquire) && progress_cancel.is_cancelled()),
        )?;
        let target = Arc::new(InterruptTarget {
            handle: conn.get_interrupt_handle(),
            gate: Mutex::new(()),
        });
        let waker = Waker::from(Arc::clone(&target));
        let mut registration = Box::pin(cancel.clone().cancelled_owned());
        // One poll registers the waker. Ready means cancellation already happened.
        if registration
            .as_mut()
            .poll(&mut Context::from_waker(&waker))
            .is_ready()
        {
            target.interrupt_unless_gated();
        }
        Ok(Self {
            _registration: registration,
            target,
            held,
        })
    }

    /// Prevents both the waker and the progress handler from interrupting until
    /// the guard is dropped. Waits for an interrupt already in flight. Not
    /// reentrant.
    pub(crate) fn hold(&self) -> HoldGuard<'_> {
        let gate = self
            .target
            .gate
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        self.held.store(true, Ordering::Release);
        HoldGuard {
            held: &self.held,
            _gate: gate,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn installed() -> (Connection, CancellationToken, CancelWatcher) {
        let mut conn = Connection::open_in_memory().expect("in-memory database");
        let token = CancellationToken::new();
        let watcher = CancelWatcher::install(&mut conn, &token).expect("watcher");
        (conn, token, watcher)
    }

    #[test]
    fn cancel_interrupts_before_it_returns() {
        let (conn, token, _watcher) = installed();
        assert!(!conn.is_interrupted());
        token.cancel();
        assert!(conn.is_interrupted());
    }

    #[test]
    fn already_cancelled_token_interrupts_on_install() {
        let mut conn = Connection::open_in_memory().expect("in-memory database");
        let token = CancellationToken::new();
        token.cancel();
        let _watcher = CancelWatcher::install(&mut conn, &token).expect("watcher");
        assert!(conn.is_interrupted());
    }

    #[test]
    fn held_gate_suppresses_interrupt_without_blocking_cancel() {
        let (conn, token, watcher) = installed();
        let gate = watcher.hold();
        // Same thread: a blocking lock in the waker would deadlock here.
        token.cancel();
        assert!(!conn.is_interrupted());
        drop(gate);
    }

    /// Runs far more than `PROGRESS_OPS` virtual machine instructions.
    fn run_long_statement(conn: &Connection) -> rusqlite::Result<i64> {
        conn.query_row(
            "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<10000) \
             SELECT count(*) FROM n",
            [],
            |row| row.get(0),
        )
    }

    fn assert_long_statement_is_interrupted(conn: &Connection) {
        let error = run_long_statement(conn).expect_err("cancelled statement");
        assert_eq!(
            error.sqlite_error_code(),
            Some(rusqlite::ErrorCode::OperationInterrupted)
        );
    }

    #[test]
    fn held_gate_also_silences_the_progress_handler_until_dropped() {
        let (conn, token, watcher) = installed();
        let gate = watcher.hold();
        token.cancel();
        assert_eq!(run_long_statement(&conn), Ok(10_001));
        drop(gate);
        assert_long_statement_is_interrupted(&conn);
    }

    #[test]
    fn unwinding_out_of_a_held_gate_restores_cancellation() {
        let (conn, token, watcher) = installed();
        let unwound = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _gate = watcher.hold();
            std::panic::resume_unwind(Box::new(()));
        }));
        assert!(unwound.is_err());
        // The waker still interrupts despite the poisoned mutex.
        token.cancel();
        assert!(conn.is_interrupted());
        assert_long_statement_is_interrupted(&conn);
    }

    #[test]
    fn drop_releases_the_waker_and_interrupt_handle() {
        let (conn, token, watcher) = installed();
        let target = Arc::downgrade(&watcher.target);
        drop(watcher);
        assert!(target.upgrade().is_none());
        token.cancel();
        assert!(!conn.is_interrupted());
    }
}
