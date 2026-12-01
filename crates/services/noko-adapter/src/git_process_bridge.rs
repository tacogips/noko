//! Bounded synchronous Git callbacks backed by asynchronous process custody.
use crate::command_result::{AdmittedExecution, CommandLifecycle, run_admitted_with_custody};
use noko_procrun::{CommandSpec, ProcessRunner, RunResult};
use noko_sandbox::AdmissionPool;
use noko_session::AdapterError;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

type Custody = Arc<dyn Send + Sync>;
type CommandCallback = dyn FnMut(CommandSpec) -> Result<RunResult, ()>;
type CustodyCallback = dyn FnMut(Custody);

/// Host-owned bounds and supervisor for a synchronous finalization operation.
pub struct GitProcessBridge {
    pub pool: Arc<AdmissionPool>,
    pub runner: Arc<dyn ProcessRunner>,
    pub weight: u8,
    /// Limits blocking operations, including those whose runner never settles.
    pub operations: Arc<Semaphore>,
}

struct CancelOnDrop(CancellationToken);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl GitProcessBridge {
    /// Execute one operation off the async executor. The operation must register
    /// its store lock before issuing commands and must stop after a callback error.
    /// An unverified shutdown fences admission and retains the registered lock.
    pub async fn execute<T, F>(
        &self,
        deadline: tokio::time::Instant,
        cancel: CancellationToken,
        operation: F,
    ) -> Result<T, AdapterError>
    where
        T: Send + 'static,
        F: FnOnce(&mut CommandCallback, &mut CustodyCallback, &mut dyn FnMut() -> bool) -> T
            + Send
            + 'static,
    {
        let permit = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(AdapterError("Git operation cancelled".into())),
            result = tokio::time::timeout_at(deadline, self.operations.clone().acquire_owned()) =>
                result.map_err(|_| AdapterError("Git operation deadline exceeded".into()))?
                    .map_err(|_| AdapterError("Git operation unavailable".into()))?,
        };
        let child_cancel = cancel.child_token();
        let _guard = CancelOnDrop(child_cancel.clone());
        let pool = self.pool.clone();
        let runner = self.runner.clone();
        let weight = self.weight;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            // Keep process supervision alive even if the calling runtime shuts down.
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| AdapterError("Git supervisor unavailable".into()))?;
            let custody: Arc<Mutex<Option<Custody>>> = Arc::default();
            let registered = custody.clone();
            let mut retain = move |lock: Custody| {
                *registered.lock().unwrap_or_else(|e| e.into_inner()) = Some(lock);
            };
            let lifecycle = Arc::new(CommandLifecycle::default());
            let failed = Arc::new(AtomicBool::new(false));
            let callback_failed = failed.clone();
            let operation_cancel = child_cancel.clone();
            let mut run = move |spec: CommandSpec| {
                if callback_failed.load(Ordering::Acquire) || spec.inherit_env || child_cancel.is_cancelled() || tokio::time::Instant::now() >= deadline {
                    callback_failed.store(true, Ordering::Release);
                    return Err(());
                }
                let Some(held) = custody.lock().unwrap_or_else(|e| e.into_inner()).clone() else {
                    callback_failed.store(true, Ordering::Release);
                    return Err(());
                };
                let result = runtime.block_on(async {
                    let future = run_admitted_with_custody(AdmittedExecution {
                        lifecycle: &lifecycle, pool: &pool, runner: &runner, weight,
                        deadline, spec, cancel: &child_cancel, custody: Some(held),
                    });
                    tokio::pin!(future);
                    let report = tokio::select! {
                        result = &mut future => result,
                        () = child_cancel.cancelled() => {
                            tokio::time::timeout(std::time::Duration::from_secs(6), &mut future).await.map_err(|_| ())?
                        }
                        () = tokio::time::sleep_until(deadline) => {
                            child_cancel.cancel();
                            tokio::time::timeout(std::time::Duration::from_secs(6), &mut future).await.map_err(|_| ())?
                        }
                    }.map_err(|_| ())?;
                    report.result.map_err(|_| ())
                });
                if result.is_err() { callback_failed.store(true, Ordering::Release); }
                result
            };
            let cancel_check = operation_cancel.clone();
            let mut cancelled = move || cancel_check.is_cancelled() || tokio::time::Instant::now() >= deadline;
            let result = operation(&mut run, &mut retain, &mut cancelled);
            if failed.load(Ordering::Acquire) || operation_cancel.is_cancelled() || tokio::time::Instant::now() >= deadline {
                Err(AdapterError("Git operation did not settle successfully".into()))
            } else {
                Ok(result)
            }
        }).await.map_err(|_| AdapterError("Git operation failed".into()))?
    }
}

#[cfg(test)]
#[path = "git_process_bridge_tests.rs"]
mod tests;
