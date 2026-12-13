//! Cancellation registration for synchronous Turso connections.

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

use super::SqlitexError;

const PROGRESS_OPS: u64 = 1_000;

struct InterruptTarget {
    conn: Arc<::turso::core::Connection>,
    gate: Mutex<()>,
}

impl InterruptTarget {
    fn interrupt_unless_gated(&self) {
        let _gate = match self.gate.try_lock() {
            Ok(gate) => gate,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return,
        };
        self.conn.interrupt();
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

/// Owns the token registration for the connection's lifetime.
pub(crate) struct CancelWatcher {
    _registration: Pin<Box<WaitForCancellationFutureOwned>>,
    target: Arc<InterruptTarget>,
    held: Arc<AtomicBool>,
}

/// Keeps commit or rollback from being interrupted while held.
#[must_use = "cancellation is only suppressed while the guard is alive"]
pub(crate) struct HoldGuard<'a> {
    held: &'a AtomicBool,
    _gate: MutexGuard<'a, ()>,
}

impl Drop for HoldGuard<'_> {
    fn drop(&mut self) {
        self.held.store(false, Ordering::Release);
    }
}

impl CancelWatcher {
    pub(crate) fn install(
        conn: Arc<::turso::core::Connection>,
        cancel: &CancellationToken,
    ) -> Self {
        let held = Arc::new(AtomicBool::new(false));
        let progress_held = Arc::clone(&held);
        let progress_cancel = cancel.clone();
        conn.set_progress_handler(
            PROGRESS_OPS,
            Some(Box::new(move || {
                !progress_held.load(Ordering::Acquire) && progress_cancel.is_cancelled()
            })),
        );
        let target = Arc::new(InterruptTarget {
            conn,
            gate: Mutex::new(()),
        });
        let waker = Waker::from(Arc::clone(&target));
        let mut registration = Box::pin(cancel.clone().cancelled_owned());
        if registration
            .as_mut()
            .poll(&mut Context::from_waker(&waker))
            .is_ready()
        {
            target.interrupt_unless_gated();
        }
        Self {
            _registration: registration,
            target,
            held,
        }
    }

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

/// Turso ignores interrupts while idle, so check before every operation.
pub(crate) fn check_cancel(cancel: &CancellationToken) -> Result<(), SqlitexError> {
    if cancel.is_cancelled() {
        Err(SqlitexError::Cancelled)
    } else {
        Ok(())
    }
}
