//! Shared fail-stop admission and process lifecycle for host-owned commands.
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, ShutdownProof, UnverifiedProcess,
};
use noko_sandbox::{AdmissionLease, AdmissionPool};
use noko_session::AdapterError;
use std::{
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct State {
    generation: u64,
    busy: bool,
    fenced: bool,
    lease: Option<AdmissionLease>,
    owners: Vec<UnverifiedProcess>,
    custody: Option<Arc<dyn Send + Sync>>,
}
static QUARANTINE: OnceLock<Mutex<Vec<State>>> = OnceLock::new();
/// Retains admission and process ownership when shutdown cannot be proved.
#[derive(Default)]
pub struct CommandLifecycle {
    state: Mutex<State>,
}
impl Drop for CommandLifecycle {
    fn drop(&mut self) {
        let state = self.state.get_mut().unwrap_or_else(|e| e.into_inner());
        if state.busy || state.fenced {
            QUARANTINE
                .get_or_init(|| Mutex::new(Vec::new()))
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(std::mem::take(state));
        }
    }
}

fn retain_owner(state: &mut State, owner: UnverifiedProcess) {
    if !state.owners.iter().any(|item| item.same_process(&owner)) {
        state.owners.push(owner);
    }
}

fn settle(lifecycle: &CommandLifecycle, report: &ProcessReport) -> bool {
    let mut state = lifecycle.state.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(owner) = &report.owner {
        retain_owner(&mut state, owner.clone());
    }
    if report.shutdown == ShutdownProof::Unverified {
        state.fenced = true;
        return false;
    }
    if state
        .lease
        .as_mut()
        .is_some_and(|lease| lease.confirm_stopped(report.shutdown).is_ok())
    {
        state.lease = None;
        state.owners.clear();
        state.custody = None;
        state.busy = false;
        state.fenced = false;
        true
    } else {
        state.fenced = true;
        false
    }
}

struct InvocationGuard {
    lifecycle: Arc<CommandLifecycle>,
    cancel: Option<tokio_util::sync::CancellationToken>,
    armed: bool,
    generation: u64,
}
impl Drop for InvocationGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let mut state = self
            .lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if state.generation != self.generation {
            return;
        }
        if state.lease.is_some() {
            state.fenced = true;
            if let Some(cancel) = &self.cancel {
                cancel.cancel();
            }
        } else {
            state.busy = false;
        }
    }
}
/// Run a host-validated specification while retaining admission until shutdown is proven.
pub async fn run_admitted(
    lifecycle: &Arc<CommandLifecycle>,
    pool: &Arc<AdmissionPool>,
    runner: &Arc<dyn ProcessRunner>,
    weight: u8,
    deadline: tokio::time::Instant,
    spec: CommandSpec,
    cancel: &CancellationToken,
) -> Result<ProcessReport, AdapterError> {
    run_admitted_with_custody(AdmittedExecution {
        lifecycle,
        pool,
        runner,
        weight,
        deadline,
        spec,
        cancel,
        custody: None,
    })
    .await
}

/// Host-owned inputs to a fail-stop admitted invocation.
pub struct AdmittedExecution<'a> {
    pub lifecycle: &'a Arc<CommandLifecycle>,
    pub pool: &'a Arc<AdmissionPool>,
    pub runner: &'a Arc<dyn ProcessRunner>,
    pub weight: u8,
    pub deadline: tokio::time::Instant,
    pub spec: CommandSpec,
    pub cancel: &'a CancellationToken,
    /// Resources that must remain alive until the process is confirmed stopped.
    pub custody: Option<Arc<dyn Send + Sync>>,
}

/// Run an admitted process while retaining its custody on unverified shutdown.
pub async fn run_admitted_with_custody(
    execution: AdmittedExecution<'_>,
) -> Result<ProcessReport, AdapterError> {
    let AdmittedExecution {
        lifecycle,
        pool,
        runner,
        weight,
        deadline,
        spec,
        cancel,
        custody,
    } = execution;
    let generation = {
        let mut state = lifecycle.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.busy || state.fenced {
            return Err(AdapterError("command lifecycle unavailable".into()));
        }
        state.busy = true;
        state.generation = state.generation.wrapping_add(1);
        state.generation
    };
    let mut guard = InvocationGuard {
        lifecycle: lifecycle.clone(),
        cancel: None,
        armed: true,
        generation,
    };
    let mut lease = match pool.acquire(weight, deadline, cancel).await {
        Ok(l) => l,
        Err(_) => return Err(AdapterError("command admission failed".into())),
    };
    if lease.arm_fail_stop().is_err() {
        let mut state = lifecycle.state.lock().unwrap_or_else(|e| e.into_inner());
        state.fenced = true;
        state.lease = Some(lease);
        return Err(AdapterError("command admission fencing failed".into()));
    }
    {
        let mut state = lifecycle.state.lock().unwrap_or_else(|e| e.into_inner());
        state.lease = Some(lease);
        state.custody = custody;
    }
    let lifecycle = lifecycle.clone();
    let runner = runner.clone();
    let cancel = cancel.clone();
    let dropped = tokio_util::sync::CancellationToken::new();
    guard.cancel = Some(dropped.clone());
    let task = tokio::spawn(async move {
        let observed = lifecycle.clone();
        let observer = Arc::new(move |owner| {
            let mut state = observed.state.lock().unwrap_or_else(|e| e.into_inner());
            retain_owner(&mut state, owner);
        });
        let report = tokio::select! {
            report = runner.run_with_owner(spec, cancel, observer) => report,
            () = dropped.cancelled() => {
                let owners = lifecycle.state.lock().unwrap_or_else(|e| e.into_inner()).owners.clone();
                let mut stopped = !owners.is_empty();
                for owner in owners {
                    #[cfg(unix)]
                    { stopped &= matches!(tokio::time::timeout(Duration::from_secs(5), owner.stop_and_wait()).await, Ok(Ok(()))); }
                    #[cfg(not(unix))]
                    { let _ = owner; stopped = false; }
                }
                ProcessReport { result: Err(ProcrunError::Cancelled), shutdown: if stopped { ShutdownProof::ConfirmedStopped } else { ShutdownProof::Unverified }, owner: None }
            }
        };
        let settled = settle(&lifecycle, &report);
        (report, settled)
    });
    let (report, settled) = task
        .await
        .map_err(|_| AdapterError("command lifecycle unavailable".into()))?;
    guard.armed = false;
    if !settled {
        return Err(AdapterError("command shutdown unverified".into()));
    }
    Ok(report)
}

impl CommandLifecycle {
    /// Whether all process and admission ownership has settled.
    #[must_use]
    pub fn teardown_verified(&self) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        !state.busy
            && !state.fenced
            && state.lease.is_none()
            && state.owners.is_empty()
            && state.custody.is_none()
    }
}
