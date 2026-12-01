//! Explicit host port for the as-yet-unimplemented privileged broker protocol.
use std::{future::Future, path::PathBuf, pin::Pin, sync::Arc};

use noko_procrun::{CommandSpec, RunResult, ShutdownProof};
use noko_sandbox::{
    ContainerLimits, ContainerRuntime, HostPaths, ResolvedContainer, SandboxPolicy,
    mount_broker::{DockerEngine, EngineIoControl, HostEngineConfig},
};
use noko_session::AdapterError;
use tokio_util::sync::CancellationToken;

use super::NativeAdapter;

/// Trusted host-provisioned endpoint and the exact runtime and runner it serves.
pub struct LinuxBroker {
    engine: Arc<HostEngineConfig>,
    runtime: ContainerRuntime,
    runner: PathBuf,
    port: Arc<dyn LinuxBrokerPort>,
}
impl LinuxBroker {
    /// Configuration must originate from the host, never from a workflow.
    pub fn new(
        engine: Arc<HostEngineConfig>,
        runtime: ContainerRuntime,
        runner: PathBuf,
        port: Arc<dyn LinuxBrokerPort>,
    ) -> Result<Self, &'static str> {
        if !matches!(runtime, ContainerRuntime::Docker | ContainerRuntime::Podman)
            || !runner.is_absolute()
            || runner.components().any(|c| {
                matches!(
                    c,
                    std::path::Component::ParentDir | std::path::Component::CurDir
                )
            })
        {
            return Err("invalid broker runtime authority");
        }
        Ok(Self {
            engine,
            runtime,
            runner,
            port,
        })
    }
}

/// Admitted request delivered to a trusted host broker implementation.
pub struct LinuxBrokerExecution<'a> {
    pub target: &'a ResolvedContainer,
    pub policy: &'a SandboxPolicy,
    pub host: &'a HostPaths,
    pub limits: ContainerLimits,
    pub command: CommandSpec,
    /// The exact host-owned engine authority, preserving its identity for grant validation.
    pub engine: &'a Arc<HostEngineConfig>,
    pub cancel: CancellationToken,
    /// Bound on waiting for interrupted cleanup and its proof.
    pub teardown_timeout: std::time::Duration,
}
/// The broker must report verified exact-container removal and stage retirement
/// before returning `ConfirmedStopped`; ambiguity must return `Unverified`.
pub struct LinuxBrokerReport {
    pub result: Result<RunResult, String>,
    pub shutdown: ShutdownProof,
}
/// Host-implemented privileged helper boundary. Implementations must retain
/// custody and use the authenticated engine and `ScopedAttempt` lifecycle.
/// The repository does not yet provide the helper transport or IO protocol.
pub trait LinuxBrokerPort: Send + Sync {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>>;
}
struct CancelOnDrop(EngineIoControl);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

async fn qualify_engine(
    engine: Arc<HostEngineConfig>,
    runtime: ContainerRuntime,
    deadline: std::time::Instant,
    cancel: &CancellationToken,
) -> bool {
    let control = EngineIoControl::new(deadline);
    let _guard = CancelOnDrop(control.clone());
    let worker_control = control.clone();
    let mut worker = tokio::task::spawn_blocking(move || {
        DockerEngine::connect_with_control(&engine, worker_control)
            .is_ok_and(|engine| engine.runtime() == runtime)
    });
    let qualified = tokio::select! {
        result = &mut worker => result.unwrap_or(false),
        _ = cancel.cancelled() => false,
        _ = tokio::time::sleep_until(deadline.into()) => false,
    };
    qualified && !cancel.is_cancelled() && std::time::Instant::now() < deadline
}

#[cfg(test)]
mod preflight_tests;

impl NativeAdapter {
    pub(super) async fn run_linux_broker(
        &self,
        target: &ResolvedContainer,
        command: CommandSpec,
        cancel: CancellationToken,
        teardown_timeout: std::time::Duration,
    ) -> Result<RunResult, AdapterError> {
        let broker = self
            .broker
            .as_ref()
            .ok_or_else(|| AdapterError("Linux container broker is not configured".into()))?;
        if target.runtime() != broker.runtime || target.runner_path() != broker.runner {
            return Err(AdapterError(
                "container target differs from broker authority".into(),
            ));
        }
        let deadline = command
            .deadline
            .and_then(|d| (d - chrono::Utc::now()).to_std().ok())
            .filter(|d| !d.is_zero())
            .and_then(|d| std::time::Instant::now().checked_add(d))
            .ok_or_else(|| AdapterError("container execution deadline expired".into()))?;
        let qualified =
            qualify_engine(broker.engine.clone(), broker.runtime, deadline, &cancel).await;
        if !qualified || cancel.is_cancelled() || std::time::Instant::now() >= deadline {
            return Err(AdapterError(
                "container engine is unavailable or unqualified".into(),
            ));
        }
        {
            let mut state = self
                .config
                .lifecycle
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if cancel.is_cancelled() || std::time::Instant::now() >= deadline {
                return Err(AdapterError(
                    "container engine is unavailable or unqualified".into(),
                ));
            }
            state.proof = Some(ShutdownProof::Unverified);
        }
        let report = broker
            .port
            .execute(LinuxBrokerExecution {
                target,
                policy: &self.config.policy,
                host: &self.config.host,
                limits: self.config.container_limits,
                command,
                engine: &broker.engine,
                cancel,
                teardown_timeout,
            })
            .await;
        self.config
            .lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .proof = Some(report.shutdown);
        if report.result.is_ok() && report.shutdown != ShutdownProof::ConfirmedStopped {
            return Err(AdapterError("container completion is unverified".into()));
        }
        let result = report
            .result
            .map_err(|_| AdapterError("container execution failed".into()))?;
        if result.stdout.len() as u64 > super::MAX_IO
            || result.stderr.len() as u64 > super::MAX_IO
            || result.stdout.len() as u64 + result.stderr.len() as u64 > super::MAX_IO
        {
            return Err(AdapterError("container output exceeds limit".into()));
        }
        Ok(result)
    }
}
