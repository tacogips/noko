//! Host-owned execution of a single admitted Native grant.
use super::{LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport};
use noko_procrun::{CommandSpec, RunResult, ShutdownProof, StreamKind};
use noko_sandbox::{
    StdioLimits,
    mount_broker::{
        EngineIoControl, HostNativeGrant, HostStageProvision, HostStageWitness, OutputPoll,
        RetirementFailure, ScopedAttempt,
    },
    validate_sandbox_policy,
};
use std::{
    future::Future,
    os::unix::net::UnixStream,
    pin::Pin,
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

/// Unsettled authority retained by the trusted host for explicit recovery.
pub enum NativeBrokerRecovery {
    Grant(HostNativeGrant),
    Provision(HostStageProvision),
    Attempt(ScopedAttempt<'static>, HostStageWitness),
    Retirement(RetirementFailure, HostStageWitness),
}

static QUARANTINE: OnceLock<Mutex<Vec<NativeBrokerRecovery>>> = OnceLock::new();
/// Transfer quarantined authority to a trusted host recovery owner.
/// Workers still in flight publish their outcomes when they terminate.
pub fn take_quarantined_native_broker_recovery() -> Vec<NativeBrokerRecovery> {
    std::mem::take(
        &mut *QUARANTINE
            .get_or_init(|| Mutex::new(Vec::new()))
            .lock()
            .unwrap_or_else(|e| e.into_inner()),
    )
}
struct RecoveryStore(Mutex<Vec<NativeBrokerRecovery>>);
impl Drop for RecoveryStore {
    fn drop(&mut self) {
        let items = self.0.get_mut().unwrap_or_else(|e| e.into_inner());
        QUARANTINE
            .get_or_init(|| Mutex::new(Vec::new()))
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .append(items);
    }
}

/// One-shot port, retaining all unresolved authority until the host takes it.
pub struct OwnedLinuxBrokerPort {
    grant: Mutex<Option<HostNativeGrant>>,
    principal: UnixStream,
    recovery: Arc<RecoveryStore>,
}
impl OwnedLinuxBrokerPort {
    pub fn new(grant: HostNativeGrant, principal: UnixStream) -> Self {
        Self {
            grant: Mutex::new(Some(grant)),
            principal,
            recovery: Arc::new(RecoveryStore(Mutex::new(Vec::new()))),
        }
    }
    /// Transfer unresolved authority to a trusted host recovery owner.
    pub fn take_recovery(&self) -> Vec<NativeBrokerRecovery> {
        std::mem::take(&mut *self.recovery.0.lock().unwrap_or_else(|e| e.into_inner()))
    }
}
impl Drop for OwnedLinuxBrokerPort {
    fn drop(&mut self) {
        if let Some(grant) = self
            .grant
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            retain(&self.recovery, NativeBrokerRecovery::Grant(grant));
        }
    }
}
struct CancelOnDrop(EngineIoControl);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}
fn failure() -> LinuxBrokerReport {
    LinuxBrokerReport {
        result: Err("native broker execution failed".into()),
        shutdown: ShutdownProof::Unverified,
    }
}
fn retain(recovery: &RecoveryStore, item: NativeBrokerRecovery) {
    recovery
        .0
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push(item);
}
impl LinuxBrokerPort for OwnedLinuxBrokerPort {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        Box::pin(async move {
            let Some(grant) = self.grant.lock().unwrap_or_else(|e| e.into_inner()).take() else {
                return failure();
            };
            let remaining = request
                .command
                .deadline
                .and_then(|d| (d - chrono::Utc::now()).to_std().ok())
                .filter(|d| !d.is_zero());
            let Some(deadline) = remaining.and_then(|d| Instant::now().checked_add(d)) else {
                retain(&self.recovery, NativeBrokerRecovery::Grant(grant));
                return failure();
            };
            let principal = match self.principal.try_clone() {
                Ok(s) => s,
                Err(_) => {
                    retain(&self.recovery, NativeBrokerRecovery::Grant(grant));
                    return failure();
                }
            };
            let control = EngineIoControl::new(deadline);
            let guard = CancelOnDrop(control.clone());
            let recovery = self.recovery.clone();
            let command = request.command;
            let target = request.target.clone();
            let policy = request.policy.clone();
            let host = request.host.clone();
            let engine = request.engine.clone();
            let limits = request.limits;
            let worker_control = control.clone();
            let mut worker = tokio::task::spawn_blocking(move || {
                let approved = match validate_sandbox_policy(&policy, &host) {
                    Ok(value) => value,
                    Err(_) => {
                        retain(&recovery, NativeBrokerRecovery::Grant(grant));
                        return failure();
                    }
                };
                if grant
                    .validate_request(&target, &engine, &command, &approved, limits)
                    .is_err()
                {
                    retain(&recovery, NativeBrokerRecovery::Grant(grant));
                    return failure();
                }
                run(grant, principal, command, worker_control, recovery)
            });
            let report = tokio::select! {
                result = &mut worker => result.unwrap_or_else(|_| failure()),
                _ = request.cancel.cancelled() => {
                    control.cancel();
                    await_cleanup(&mut worker, request.teardown_timeout).await
                },
                _ = tokio::time::sleep_until(deadline.into()) => {
                    control.cancel();
                    await_cleanup(&mut worker, request.teardown_timeout).await
                }
            };
            drop(guard);
            report
        })
    }
}
async fn await_cleanup(
    worker: &mut tokio::task::JoinHandle<LinuxBrokerReport>,
    budget: Duration,
) -> LinuxBrokerReport {
    match tokio::time::timeout(budget, worker).await {
        Ok(Ok(report)) => report,
        _ => failure(),
    }
}
fn run(
    grant: HostNativeGrant,
    principal: UnixStream,
    command: CommandSpec,
    control: EngineIoControl,
    recovery: Arc<RecoveryStore>,
) -> LinuxBrokerReport {
    let (provision, target, engine, workload, destinations) = grant.into_launch_parts();
    let peer = provision.peer();
    let (attempt, witness) = match provision.into_owned_attempt(&principal, engine, control) {
        Ok(value) => value,
        Err(error) => {
            retain(&recovery, NativeBrokerRecovery::Provision(error.provision));
            return failure();
        }
    };
    let paths: Option<Vec<&str>> = destinations.iter().map(|p| p.to_str()).collect();
    let requested = StdioLimits::of(&command);
    // Every requested limit is bounded by the node limits, far below usize::MAX.
    let limits = (
        requested.stdout as usize,
        requested.stderr as usize,
        requested.total as usize,
    );
    let result =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<RunResult, ()> {
            let paths = paths.ok_or(())?;
            attempt
                .configure_output(limits.0, limits.1, limits.2)
                .map_err(|_| ())?;
            attempt
                .create_stopped_with_workload(
                    &witness.bindings(),
                    &paths,
                    target.image(),
                    peer.0,
                    peer.1,
                    &workload,
                )
                .map_err(|_| ())?;
            attempt.start().map_err(|_| ())?;
            let mut lines = [Vec::new(), Vec::new()];
            let mut line_order = [None, None];
            let mut line_total = 0usize;
            loop {
                match attempt.poll_output().map_err(|_| ())? {
                    OutputPoll::Pending => continue,
                    OutputPoll::Finished => break,
                    OutputPoll::Progress { stderr, bytes } => {
                        let kind = if stderr {
                            StreamKind::Stderr
                        } else {
                            StreamKind::Stdout
                        };
                        if let Some(callback) = &command.on_chunk {
                            callback(kind, &bytes);
                        }
                        if let Some(callback) = &command.on_line {
                            let remaining = limits.2.saturating_sub(line_total);
                            for byte in bytes.iter().take(remaining) {
                                let index = usize::from(stderr);
                                let line = &mut lines[index];
                                if line.is_empty() {
                                    line_order[index] = Some(line_total);
                                }
                                line.push(*byte);
                                if *byte == b'\n' {
                                    callback(kind, line);
                                    line.clear();
                                    line_order[index] = None;
                                }
                                line_total = line_total.saturating_add(1);
                            }
                            line_total =
                                line_total.saturating_add(bytes.len().saturating_sub(remaining));
                        }
                    }
                }
            }
            if let Some(callback) = &command.on_line {
                let indices = if line_order[1] < line_order[0] {
                    [1, 0]
                } else {
                    [0, 1]
                };
                for i in indices {
                    let line = &lines[i];
                    if !line.is_empty() {
                        callback(
                            if i == 0 {
                                StreamKind::Stdout
                            } else {
                                StreamKind::Stderr
                            },
                            line,
                        );
                    }
                }
            }
            let observation = loop {
                match attempt.observe(limits.0, limits.1, limits.2) {
                    Ok(value) => break value,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(10))
                    }
                    Err(_) => return Err(()),
                }
            };
            Ok(RunResult {
                stdout_retained_bytes: observation.stdout.len() as u64,
                stdout_invalid_utf8: std::str::from_utf8(&observation.stdout).is_err(),
                stdout: observation.stdout,
                stderr: observation.stderr,
                exit_code: observation.exit_code,
                signaled: false,
                truncated: observation.truncated,
                survivors: 0,
            })
        }))
        .unwrap_or(Err(()));
    if result.is_err() {
        let _ = attempt.cancel();
    }
    if attempt.remove_and_settle().is_err() {
        retain(&recovery, NativeBrokerRecovery::Attempt(attempt, witness));
        return failure();
    }
    match attempt.retire() {
        Ok(()) => LinuxBrokerReport {
            result: result.map_err(|_| "native broker execution failed".into()),
            shutdown: ShutdownProof::ConfirmedStopped,
        },
        Err(error) => {
            retain(&recovery, NativeBrokerRecovery::Retirement(error, witness));
            failure()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::oneshot;

    #[tokio::test]
    async fn cleanup_proof_is_returned_within_budget() {
        let (release, wait) = oneshot::channel();
        let mut worker = tokio::spawn(async move {
            wait.await.unwrap();
            LinuxBrokerReport {
                result: Err("cancelled".into()),
                shutdown: ShutdownProof::ConfirmedStopped,
            }
        });
        release.send(()).unwrap();
        let report = await_cleanup(&mut worker, Duration::from_secs(1)).await;
        assert_eq!(report.shutdown, ShutdownProof::ConfirmedStopped);
    }

    #[tokio::test]
    async fn expired_wait_leaves_worker_owned_until_it_finishes() {
        let (release, wait) = oneshot::channel();
        let (finished, completion) = oneshot::channel();
        let mut worker = tokio::spawn(async move {
            wait.await.unwrap();
            finished.send(()).unwrap();
            failure()
        });
        let report = await_cleanup(&mut worker, Duration::ZERO).await;
        assert_eq!(report.shutdown, ShutdownProof::Unverified);
        drop(worker);
        release.send(()).unwrap();
        completion.await.unwrap();
    }
}
