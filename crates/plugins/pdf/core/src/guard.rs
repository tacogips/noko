use crate::{
    error::{ErrorKind, PdfError},
    limits::Limits,
};
use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    sync::mpsc,
    thread,
    time::Duration,
};
/// Runs with a bounded wait. On timeout the worker is detached. Release binaries rely on a child-process supervisor because panic=abort and stack overflow aborts.
pub fn run_guarded<T: Send + 'static>(
    limits: &Limits,
    f: impl FnOnce() -> Result<T, PdfError> + Send + 'static,
) -> Result<T, PdfError> {
    let (tx, rx) = mpsc::channel();
    thread::Builder::new()
        .stack_size(64 * 1024 * 1024)
        .spawn(move || {
            let result = catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| {
                Err(PdfError::new(
                    ErrorKind::LibraryPanic,
                    "PDF operation panicked",
                ))
            });
            let _ = tx.send(result);
        })
        .map_err(|_| PdfError::new(ErrorKind::WorkerFailed, "failed to start worker"))?;
    match rx.recv_timeout(Duration::from_millis(limits.timeout_ms)) {
        Ok(result) => result,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            Err(PdfError::new(ErrorKind::Timeout, "PDF operation timed out"))
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            Err(PdfError::new(ErrorKind::WorkerFailed, "PDF worker failed"))
        }
    }
}
