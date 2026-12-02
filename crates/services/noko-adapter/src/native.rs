//! Host-bound, admission-controlled native execution.

use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, SystemTime},
};

use noko_procrun::{
    CommandSpec, ProcessRunner, ProcrunError, RunResult, ShutdownProof, UnverifiedProcess,
};
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptExecutionContext, LegacyTeardownHook, LegacyTeardownPolicy, MonitoredNodeAdapter,
    MonitoredStdioExecutor, ObservedBackendEvent,
};
use noko_sandbox::{
    AdmissionLease, AdmissionPool, ContainerLimits, HostPaths, ResolvedContainer, SandboxBackend,
    SandboxPolicy,
};
#[cfg(not(target_os = "linux"))]
use noko_sandbox::{OciRunError, WorkflowContainer};
use noko_session::{
    AdapterError, AdapterFuture, ExecutionId, NodeOutcome, NodePayload, ToolPolicyPreset,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

#[cfg(target_os = "linux")]
mod broker;
#[cfg(target_os = "linux")]
mod owned_broker;
#[cfg(target_os = "linux")]
pub use broker::{LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport};
#[cfg(target_os = "linux")]
pub use owned_broker::{
    NativeBrokerRecovery, OwnedLinuxBrokerPort, take_quarantined_native_broker_recovery,
};

const MAX_IO: u64 = 64 * 1024;
static HOST_FAIL_STOP: AtomicBool = AtomicBool::new(false);
static QUARANTINE: OnceLock<Mutex<Vec<State>>> = OnceLock::new();

/// Trusted host inputs for a single native execution route.
pub struct NativeHostConfig {
    pub command: Arc<dyn Fn() -> CommandSpec + Send + Sync>,
    pub policy: SandboxPolicy,
    pub host: HostPaths,
    pub container: Option<ResolvedContainer>,
    pub container_limits: ContainerLimits,
    pub pool: Arc<AdmissionPool>,
    pub weight: u8,
    pub timeout: Duration,
    pub runner: Arc<dyn ProcessRunner>,
    pub redactor: Redactor,
    /// Supplies clock and backend identity for output progress ingress.
    pub progress_event: Arc<dyn Fn() -> ObservedBackendEvent + Send + Sync>,
    /// Host-owned lifecycle; retain it for the host's entire lifetime.
    pub lifecycle: Arc<NativeLifecycle>,
}

#[derive(Default)]
struct State {
    busy: bool,
    fenced: bool,
    execution: Option<ExecutionId>,
    proof: Option<ShutdownProof>,
    lease: Option<AdmissionLease>,
    process_owners: Vec<UnverifiedProcess>,
    // Retained with quarantined process owners if shutdown cannot be verified.
    resources_guard: Vec<Box<dyn Send + Sync>>,
    #[cfg(unix)]
    resources: Vec<noko_procrun::ProcessResources>,
    #[cfg(not(target_os = "linux"))]
    container_owner: Option<OciRunError>,
}

/// Retains admission and backend owners when shutdown cannot be verified.
#[derive(Default)]
pub struct NativeLifecycle {
    state: Mutex<State>,
}

impl NativeLifecycle {
    /// Retain a host resource until all native execution owners have stopped.
    pub fn retain_resource(&self, resource: impl Send + Sync + 'static) {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .resources_guard
            .push(Box::new(resource));
    }

    /// Whether this lifecycle has entered a fail-stop state.
    #[must_use]
    pub fn is_fenced(&self) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).fenced
    }
}

impl Drop for NativeLifecycle {
    fn drop(&mut self) {
        let state = self.state.get_mut().unwrap_or_else(|e| e.into_inner());
        if state.busy || state.fenced {
            HOST_FAIL_STOP.store(true, Ordering::Release);
            QUARANTINE
                .get_or_init(|| Mutex::new(Vec::new()))
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(std::mem::take(state));
        }
    }
}

impl LegacyTeardownHook for NativeLifecycle {
    fn stop_and_wait<'a>(&'a self, ctx: &'a AttemptExecutionContext) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if state.execution.as_ref() == Some(&ctx.step_envelope.execution_id)
                && !state.busy
                && !state.fenced
                && matches!(
                    state.proof,
                    Some(ShutdownProof::NeverStarted | ShutdownProof::ConfirmedStopped)
                )
            {
                Ok(())
            } else {
                Err(AdapterError("native shutdown unverified".into()))
            }
        })
    }
}

struct TrackedRunner<'a> {
    inner: &'a dyn ProcessRunner,
    lifecycle: Arc<NativeLifecycle>,
}
impl ProcessRunner for TrackedRunner<'_> {
    #[cfg(unix)]
    fn retain_resources(&self, resources: noko_procrun::ProcessResources) {
        self.lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .resources
            .push(resources);
    }

    #[cfg(unix)]
    fn release_resources(&self, resources: &noko_procrun::ProcessResources) {
        self.lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .resources
            .retain(|item| !item.same_resources(resources));
    }

    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let observed = Arc::new(Mutex::new(None::<UnverifiedProcess>));
            let captured = observed.clone();
            let lifecycle = self.lifecycle.clone();
            let observer = Arc::new(move |owner: UnverifiedProcess| {
                *captured.lock().unwrap_or_else(|e| e.into_inner()) = Some(owner.clone());
                lifecycle
                    .state
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .process_owners
                    .push(owner);
            });
            let report = self.inner.run_with_owner(spec, cancel, observer).await;
            let captured = observed.lock().unwrap_or_else(|e| e.into_inner());
            let mut state = self
                .lifecycle
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if report.shutdown == ShutdownProof::Unverified {
                state.proof = Some(ShutdownProof::Unverified);
                if captured.is_none()
                    && let Some(owner) = report.owner
                {
                    state.process_owners.push(owner);
                }
            } else {
                if let Some(owner) = captured.as_ref() {
                    state
                        .process_owners
                        .retain(|item| !item.same_process(owner));
                }
                if state.proof != Some(ShutdownProof::Unverified)
                    && report.shutdown == ShutdownProof::ConfirmedStopped
                {
                    state.proof = Some(ShutdownProof::ConfirmedStopped);
                }
            }
            report.result
        })
    }
}

/// Executes the host-selected native command inside its strict sandbox route.
pub struct NativeAdapter {
    config: NativeHostConfig,
    #[cfg(target_os = "linux")]
    broker: Option<Arc<crate::LinuxBroker>>,
    #[cfg(target_os = "macos")]
    apple: Option<Arc<noko_sandbox::AppleContainerAdmission>>,
}
impl NativeAdapter {
    #[must_use]
    pub fn new(config: NativeHostConfig) -> Self {
        Self {
            config,
            #[cfg(target_os = "linux")]
            broker: None,
            #[cfg(target_os = "macos")]
            apple: None,
        }
    }

    /// Configure the trusted Linux broker for container dispatch.
    #[cfg(target_os = "linux")]
    #[must_use]
    pub fn with_linux_broker(mut self, broker: Arc<crate::LinuxBroker>) -> Self {
        self.broker = Some(broker);
        self
    }

    /// Configure the trusted Apple Container admission.
    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn with_apple_admission(
        mut self,
        admission: Arc<noko_sandbox::AppleContainerAdmission>,
    ) -> Self {
        self.apple = Some(admission);
        self
    }

    async fn execute(
        &self,
        payload: &NodePayload,
        ctx: &AttemptExecutionContext,
    ) -> Result<NodeOutcome, AdapterError> {
        let read_only = match payload.tool_policy.preset {
            ToolPolicyPreset::Default => false,
            ToolPolicyPreset::ReadOnly => true,
            _ => return Err(AdapterError("unsupported tool policy".into())),
        };
        // The container launcher does not yet expose an equivalent read-only root.
        if read_only
            && (self.config.policy.backend == SandboxBackend::Container
                || self.config.policy.ipc != noko_sandbox::SandboxIpcProfile::GeneralCommand)
        {
            return Err(AdapterError("unsupported read-only native policy".into()));
        }
        let input = payload
            .input
            .get("stdin")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .as_bytes();
        if input.len() as u64 > MAX_IO {
            return Err(AdapterError("native input exceeds limit".into()));
        }
        if self.config.timeout.is_zero() || self.config.weight == 0 {
            return Err(AdapterError("invalid native limits".into()));
        }
        let deadline = tokio::time::Instant::now()
            .checked_add(self.config.timeout)
            .ok_or_else(|| AdapterError("invalid native deadline".into()))?;
        {
            let mut state = self
                .config
                .lifecycle
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if HOST_FAIL_STOP.load(Ordering::Acquire) || state.busy || state.fenced {
                return Err(AdapterError("native lifecycle unavailable".into()));
            }
            state.busy = true;
            state.execution = Some(ctx.step_envelope.execution_id.clone());
            state.proof = Some(ShutdownProof::NeverStarted);
        }
        let acquired = self
            .config
            .pool
            .acquire(self.config.weight, deadline, &ctx.cancel)
            .await;
        let mut lease = match acquired {
            Ok(lease) => lease,
            Err(_) => {
                let _ = self.finish();
                return Err(AdapterError("native admission failed".into()));
            }
        };
        if lease.arm_fail_stop().is_err() {
            let _ = lease.confirm_stopped(ShutdownProof::NeverStarted);
            let mut state = self
                .config
                .lifecycle
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state.fenced = true;
            state.busy = false;
            state.lease = Some(lease);
            return Err(AdapterError("native admission could not be fenced".into()));
        }
        self.config
            .lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .lease = Some(lease);
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() || ctx.cancel.is_cancelled() {
            let _ = self.finish();
            return Err(AdapterError("native execution cancelled or expired".into()));
        }
        let mut spec = (self.config.command)();
        spec.inherit_env = false;
        spec.stdin = Some(input.to_vec());
        spec.stdout_limit = Some(MAX_IO);
        spec.stderr_limit = Some(MAX_IO);
        spec.output_limit = Some(MAX_IO);
        spec.on_line = None;
        let (progress_tx, mut progress_rx) = tokio::sync::mpsc::channel(1);
        spec.on_chunk = Some(Arc::new(move |_, _| {
            let _ = progress_tx.try_send(());
        }));
        spec.deadline = SystemTime::now().checked_add(remaining).map(Into::into);
        if spec.deadline.is_none() {
            let _ = self.finish();
            return Err(AdapterError("invalid native deadline".into()));
        }
        let runner = TrackedRunner {
            inner: self.config.runner.as_ref(),
            lifecycle: self.config.lifecycle.clone(),
        };
        let operation = async {
            match self.config.policy.backend {
                SandboxBackend::Seatbelt => if read_only {
                    noko_sandbox::run_seatbelt_read_only(
                        &self.config.policy,
                        &self.config.host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                } else {
                    noko_sandbox::run_seatbelt(
                        &self.config.policy,
                        &self.config.host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                }
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Bubblewrap => if read_only {
                    noko_sandbox::run_bubblewrap_read_only(
                        &self.config.policy,
                        &self.config.host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                } else {
                    noko_sandbox::run_bubblewrap(
                        &self.config.policy,
                        &self.config.host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                }
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Auto => {
                    #[cfg(target_os = "macos")]
                    {
                        if read_only {
                            noko_sandbox::run_seatbelt_read_only(
                                &self.config.policy,
                                &self.config.host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        } else {
                            noko_sandbox::run_seatbelt(
                                &self.config.policy,
                                &self.config.host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        }
                        .map_err(|_| AdapterError("native sandbox execution failed".into()))
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        if read_only {
                            noko_sandbox::run_bubblewrap_read_only(
                                &self.config.policy,
                                &self.config.host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        } else {
                            noko_sandbox::run_bubblewrap(
                                &self.config.policy,
                                &self.config.host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        }
                        .map_err(|_| AdapterError("native sandbox execution failed".into()))
                    }
                }
                SandboxBackend::Container => match &self.config.container {
                    Some(resolved) => {
                        #[cfg(target_os = "linux")]
                        {
                            if resolved.runtime() == noko_sandbox::ContainerRuntime::AppleContainer
                            {
                                return Err(AdapterError("container execution failed".into()));
                            }
                            self.run_linux_broker(
                                resolved,
                                spec,
                                ctx.cancel.clone(),
                                ctx.teardown_timeout,
                            )
                            .await
                        }
                        #[cfg(not(target_os = "linux"))]
                        {
                            let decision = WorkflowContainer::Resolved(resolved.clone());
                            #[cfg(target_os = "macos")]
                            let apple_admission = self.apple.as_deref();
                            #[cfg(not(target_os = "macos"))]
                            let apple_admission = None;
                            match noko_sandbox::run_workflow_container_admitted(
                                &decision,
                                &self.config.policy,
                                &self.config.host,
                                self.config.container_limits,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                                apple_admission,
                            )
                            .await
                            {
                                Ok(value) => Ok(value),
                                Err(error) => {
                                    if matches!(
                                        &error,
                                        OciRunError::Cleanup | OciRunError::Unverified(_)
                                    ) {
                                        let mut state = self
                                            .config
                                            .lifecycle
                                            .state
                                            .lock()
                                            .unwrap_or_else(|e| e.into_inner());
                                        state.proof = Some(ShutdownProof::Unverified);
                                        state.container_owner = Some(error);
                                    }
                                    Err(AdapterError("container execution failed".into()))
                                }
                            }
                        }
                    }
                    None => Err(AdapterError("container decision required".into())),
                },
            }
        };
        tokio::pin!(operation);
        let output = loop {
            tokio::select! {
                result = &mut operation => break result,
                Some(()) = progress_rx.recv() => {
                    let mut event = (self.config.progress_event)();
                    event.kind = "output".into();
                    event.is_heartbeat = false;
                    event.streamed_text_delta = None;
                    event.payload = serde_json::Value::Null;
                    let delivery = ctx.events.on_event(event);
                    tokio::pin!(delivery);
                    tokio::select! {
                        result = &mut operation => break result,
                        result = &mut delivery => {
                            if result.is_err() {
                                ctx.cancel.cancel();
                                let _ = operation.await;
                                break Err(AdapterError("native event delivery failed".into()));
                            }
                        }
                    }
                }
            }
        };
        self.finish()?;
        let output = output?;
        let redact = |bytes: &[u8]| {
            let mut stream = self.config.redactor.stream();
            let mut text = stream.push(&String::from_utf8_lossy(bytes));
            text.push_str(&stream.finish());
            text
        };
        let stdout = redact(&output.stdout);
        let stderr = redact(&output.stderr);
        Ok(NodeOutcome {
            output: json!({"stdout":stdout,"stderr":stderr,"exitCode":output.exit_code,"truncated":output.truncated}),
        })
    }

    fn finish(&self) -> Result<(), AdapterError> {
        let mut state = self
            .config
            .lifecycle
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let proof = state.proof.unwrap_or(ShutdownProof::Unverified);
        if proof == ShutdownProof::Unverified {
            state.fenced = true;
        } else if let Some(lease) = state.lease.as_mut()
            && lease.confirm_stopped(proof).is_err()
        {
            state.fenced = true;
        }
        if !state.fenced {
            state.lease.take();
        }
        state.busy = false;
        if state.fenced {
            Err(AdapterError("native shutdown unverified".into()))
        } else {
            Ok(())
        }
    }
}

impl MonitoredNodeAdapter for NativeAdapter {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(self.execute(payload, ctx))
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::MonitoredVerifiedBy(self.config.lifecycle.clone())
    }
}
impl MonitoredStdioExecutor for NativeAdapter {
    fn execute_stdio_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(self.execute(payload, ctx))
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::MonitoredVerifiedBy(self.config.lifecycle.clone())
    }
}

#[cfg(all(test, unix))]
mod tests;
