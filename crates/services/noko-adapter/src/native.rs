//! Host-bound, admission-controlled native execution.

use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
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
    MonitoredStdioExecutor, ObservedBackendEvent, agent::STEP_INPUT_KEY, stdio::no_output,
};
#[cfg(not(target_os = "linux"))]
use noko_sandbox::WorkflowContainer;
use noko_sandbox::{
    AdmissionLease, AdmissionPool, ContainerLimits, HostPaths, ResolvedContainer, SandboxBackend,
    SandboxPolicy, StdioLimits,
};
use noko_session::{
    AdapterError, AdapterFuture, ExecutionId, NodeOutcome, NodePayload, SessionId, ToolPolicyPreset,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

use crate::stdio_framing::{self, Captured, Invocation, StdioKind};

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

mod state_directory;
pub use state_directory::{create_native_state_lease, sweep_native_state};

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
    execution_resources: Vec<(ExecutionId, Box<dyn Send + Sync>)>,
    state_base: Option<PathBuf>,
    session_state: BTreeMap<SessionId, (ExecutionId, PathBuf)>,
    #[cfg(unix)]
    resources: Vec<noko_procrun::ProcessResources>,
    #[cfg(unix)]
    container_owner: Option<noko_sandbox::OciRunError>,
}

/// Retains admission and backend owners when shutdown cannot be verified.
#[derive(Default)]
pub struct NativeLifecycle {
    state: Mutex<State>,
}

impl NativeLifecycle {
    /// Enable execution-owned state for native routes provisioned by the host.
    pub fn enable_execution_state(&self, base: PathBuf) {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .state_base = Some(base);
    }

    /// Release the native state associated with a persisted terminal session.
    pub fn complete_session(&self, session: &SessionId) {
        let entry = self
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .session_state
            .remove(session);
        if let Some((execution, _)) = entry {
            self.complete_execution(&execution);
        }
    }

    fn execution_state(
        self: &Arc<Self>,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<Option<PathBuf>, String> {
        // The caller owns the lifecycle busy slot before reaching this method,
        // serializing lookup, creation, and registration across native steps.
        let base = {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((_, path)) = state.session_state.get(session) {
                return Ok(Some(path.clone()));
            }
            state.state_base.clone()
        };
        let Some(base) = base else { return Ok(None) };
        let (path, lease) = create_native_state_lease(&base, session, execution, self.clone())?;
        drop(lease);
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .session_state
            .insert(session.clone(), (execution.clone(), path.clone()));
        Ok(Some(path))
    }
    /// Retain a host resource until all native execution owners have stopped.
    pub fn retain_resource(&self, resource: impl Send + Sync + 'static) {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .resources_guard
            .push(Box::new(resource));
    }

    /// Settle resources belonging to a terminal execution. Unverified owners retain
    /// their resources until they can be quarantined with the lifecycle.
    pub fn complete_execution(&self, execution: &ExecutionId) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut remaining = Vec::new();
        let mut completed = Vec::new();
        for (id, resource) in std::mem::take(&mut state.execution_resources) {
            if &id == execution {
                completed.push(resource);
            } else {
                remaining.push((id, resource));
            }
        }
        state.execution_resources = remaining;
        if state.busy || state.fenced {
            state.resources_guard.extend(completed);
        } else {
            drop(state);
            drop(completed);
        }
    }

    fn retain_execution_resource(&self, execution: ExecutionId, resource: Box<dyn Send + Sync>) {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .execution_resources
            .push((execution, resource));
    }

    /// Whether this lifecycle has entered a fail-stop state.
    #[must_use]
    pub fn is_fenced(&self) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).fenced
    }
}

/// Owns an execution-scoped host resource until terminal completion is known.
/// Dropping a suspended lease retains its resource on the lifecycle for resume.
pub struct NativeStateLease {
    execution: ExecutionId,
    lifecycle: Arc<NativeLifecycle>,
    resource: Option<Box<dyn Send + Sync>>,
    terminal: bool,
}

impl NativeStateLease {
    /// Bind a resource to the execution that owns it.
    pub fn new(
        execution: ExecutionId,
        lifecycle: Arc<NativeLifecycle>,
        resource: impl Send + Sync + 'static,
    ) -> Self {
        Self {
            execution,
            lifecycle,
            resource: Some(Box::new(resource)),
            terminal: false,
        }
    }

    /// Mark the associated execution terminal before dropping the lease.
    pub fn mark_terminal(&mut self) {
        self.terminal = true;
    }
}

impl Drop for NativeStateLease {
    fn drop(&mut self) {
        if let Some(resource) = self.resource.take() {
            self.lifecycle
                .retain_execution_resource(self.execution.clone(), resource);
        }
        if self.terminal {
            self.lifecycle.complete_execution(&self.execution);
        }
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

/// Process I/O of one execution.
struct ProcessIo {
    stdin: Vec<u8>,
    stdout_limit: u64,
    stderr_limit: u64,
    output_limit: u64,
    environment: Vec<(&'static str, String)>,
}

/// Executes the host-selected native command inside its strict sandbox route.
///
/// As a monitored standard I/O executor it speaks Riela's JSONL protocol. As a
/// monitored node adapter, used by host-internal generators, it returns the raw
/// capture as `{stdout,stderr,exitCode,truncated}`.
pub struct NativeAdapter {
    config: NativeHostConfig,
    templates: bool,
    kind: StdioKind,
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
            templates: false,
            kind: StdioKind::Command,
            #[cfg(target_os = "linux")]
            broker: None,
            #[cfg(target_os = "macos")]
            apple: None,
        }
    }

    /// Render `{{path}}` placeholders of the admitted arguments and environment
    /// values from the step input at dispatch. The executable is never rendered.
    #[must_use]
    pub(crate) fn with_templates(mut self) -> Self {
        let command = (self.config.command)();
        self.templates = command
            .args
            .iter()
            .chain(self.config.policy.environment.values())
            .any(|value| value.contains("{{"));
        self
    }

    /// The authored node type, named by the invocation and its failures.
    #[must_use]
    pub(crate) fn with_kind(mut self, kind: StdioKind) -> Self {
        self.kind = kind;
        self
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

    /// Run a host-internal process and return its raw capture.
    async fn execute_capture(
        &self,
        payload: &NodePayload,
        ctx: &AttemptExecutionContext,
    ) -> Result<NodeOutcome, AdapterError> {
        let input = payload
            .input
            .get("stdin")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .as_bytes();
        if input.len() as u64 > MAX_IO {
            return Err(AdapterError("native input exceeds limit".into()));
        }
        let output = self
            .run_process(
                payload,
                ctx,
                ProcessIo {
                    stdin: input.to_vec(),
                    stdout_limit: MAX_IO,
                    stderr_limit: MAX_IO,
                    output_limit: MAX_IO,
                    environment: Vec::new(),
                },
            )
            .await?;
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

    /// Run a workflow command or container node with Riela's JSONL framing.
    async fn execute_node(
        &self,
        payload: &NodePayload,
        ctx: &AttemptExecutionContext,
    ) -> Result<NodeOutcome, AdapterError> {
        let invocation = invocation(payload, ctx);
        let stdin = invocation.line(self.kind).map_err(AdapterError)?;
        let limits = StdioLimits::NODE;
        let output = self
            .run_process(
                payload,
                ctx,
                ProcessIo {
                    stdin,
                    stdout_limit: limits.stdout,
                    stderr_limit: limits.stderr,
                    output_limit: limits.total,
                    environment: match self.kind {
                        StdioKind::Command => invocation.environment().into(),
                        StdioKind::Container => Vec::new(),
                    },
                },
            )
            .await?;
        let published = stdio_framing::output(
            self.kind,
            &invocation.node_id,
            &Captured {
                exit_code: output.exit_code,
                stdout: &output.stdout,
                stderr: &output.stderr,
            },
            &self.config.redactor,
        )
        .map_err(AdapterError)?;
        Ok(NodeOutcome {
            output: published.map_or_else(no_output, serde_json::Value::Object),
        })
    }

    async fn run_process(
        &self,
        payload: &NodePayload,
        ctx: &AttemptExecutionContext,
        io: ProcessIo,
    ) -> Result<RunResult, AdapterError> {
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
        let state_path = match self.config.lifecycle.execution_state(
            &ctx.session_envelope.session_id,
            &ctx.step_envelope.execution_id,
        ) {
            Ok(path) => path,
            Err(error) => {
                let _ = self.finish();
                return Err(AdapterError(format!(
                    "native state allocation failed: {error}"
                )));
            }
        };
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
        spec.stdin = Some(io.stdin);
        spec.stdout_limit = Some(io.stdout_limit);
        spec.stderr_limit = Some(io.stderr_limit);
        spec.output_limit = Some(io.output_limit);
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
        // Keep dispatch inputs together so an execution-scoped host can be supplied.
        let mut policy = self.config.policy.clone();
        if self.templates
            && let Err(error) = templates::apply(payload, &mut spec, &mut policy.environment)
        {
            let _ = self.finish();
            return Err(error);
        }
        // Set after rendering, so identifiers are never read as templates.
        for (key, value) in io.environment {
            policy.environment.insert(key.to_owned(), value);
        }
        let mut host = self.config.host.clone();
        if let Some(path) = state_path {
            let old = &host.state_dir;
            let rebase = |value: &mut PathBuf| {
                if let Ok(suffix) = value.strip_prefix(Path::new(old)) {
                    *value = path.join(suffix);
                }
            };
            rebase(&mut policy.working_dir);
            for value in policy
                .read_paths
                .iter_mut()
                .chain(&mut policy.write_paths)
                .chain(&mut policy.deny_write_paths)
                .chain(&mut policy.credential_paths)
            {
                rebase(value);
            }
            host.state_dir = path;
        }
        let policy = &policy;
        let host = &host;
        let operation = async {
            match self.config.policy.backend {
                SandboxBackend::Seatbelt => if read_only {
                    noko_sandbox::run_seatbelt_read_only(
                        policy,
                        host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                } else {
                    noko_sandbox::run_seatbelt(policy, host, spec, &runner, ctx.cancel.clone())
                        .await
                }
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Bubblewrap => if read_only {
                    noko_sandbox::run_bubblewrap_read_only(
                        policy,
                        host,
                        spec,
                        &runner,
                        ctx.cancel.clone(),
                    )
                    .await
                } else {
                    noko_sandbox::run_bubblewrap(policy, host, spec, &runner, ctx.cancel.clone())
                        .await
                }
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Auto => {
                    #[cfg(target_os = "macos")]
                    {
                        if read_only {
                            noko_sandbox::run_seatbelt_read_only(
                                policy,
                                host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        } else {
                            noko_sandbox::run_seatbelt(
                                policy,
                                host,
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
                                policy,
                                host,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                            )
                            .await
                        } else {
                            noko_sandbox::run_bubblewrap(
                                policy,
                                host,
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
                            // The broker serves the default engine, its own
                            // working directory and absolute executables.
                            if self.broker.is_some()
                                && noko_sandbox::default_launch(resolved)
                                && spec.path.is_absolute()
                            {
                                self.run_linux_broker(
                                    resolved,
                                    policy,
                                    host,
                                    spec,
                                    ctx.cancel.clone(),
                                    ctx.teardown_timeout,
                                )
                                .await
                            } else {
                                noko_sandbox::run_mountless_container(
                                    resolved,
                                    policy,
                                    host,
                                    self.config.container_limits,
                                    spec,
                                    &runner,
                                    ctx.cancel.clone(),
                                )
                                .await
                                .map_err(|error| self.container_failure(error))
                            }
                        }
                        #[cfg(not(target_os = "linux"))]
                        {
                            let decision = WorkflowContainer::Resolved(resolved.clone());
                            #[cfg(target_os = "macos")]
                            let apple_admission = self.apple.as_deref();
                            #[cfg(not(target_os = "macos"))]
                            let apple_admission = None;
                            noko_sandbox::run_workflow_container_admitted(
                                &decision,
                                policy,
                                host,
                                self.config.container_limits,
                                spec,
                                &runner,
                                ctx.cancel.clone(),
                                apple_admission,
                            )
                            .await
                            .map_err(|error| self.container_failure(error))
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
        output
    }

    /// Retain the owner of a container whose removal was not verified.
    #[cfg(unix)]
    fn container_failure(&self, error: noko_sandbox::OciRunError) -> AdapterError {
        use noko_sandbox::OciRunError;
        if matches!(&error, OciRunError::Cleanup | OciRunError::Unverified(_)) {
            let mut state = self
                .config
                .lifecycle
                .state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state.proof = Some(ShutdownProof::Unverified);
            state.container_owner = Some(error);
        }
        AdapterError("container execution failed".into())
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
        Box::pin(self.execute_capture(payload, ctx))
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::MonitoredVerifiedBy(self.config.lifecycle.clone())
    }
}
impl MonitoredStdioExecutor for NativeAdapter {
    fn wants_step_input(&self) -> bool {
        true
    }
    fn execute_stdio_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(self.execute_node(payload, ctx))
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::MonitoredVerifiedBy(self.config.lifecycle.clone())
    }
}

/// The invocation of the dispatching step. A caller that supplies no step input
/// sends empty variables and input.
fn invocation(payload: &NodePayload, ctx: &AttemptExecutionContext) -> Invocation {
    let step_input = payload.input.get(STEP_INPUT_KEY);
    let field = |key: &str| step_input.and_then(|input| input.get(key));
    let text = |key: &str| {
        field(key)
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned)
    };
    let object = |key: &str| {
        field(key)
            .and_then(serde_json::Value::as_object)
            .cloned()
            .unwrap_or_default()
    };
    let step_id = ctx.step_envelope.step_id.as_str().to_owned();
    Invocation {
        workflow_id: text("workflowId").unwrap_or_default(),
        workflow_execution_id: ctx.session_envelope.session_id.as_str().to_owned(),
        node_id: text("nodeId").unwrap_or_else(|| step_id.clone()),
        step_id,
        execution_index: field("executionIndex")
            .and_then(serde_json::Value::as_u64)
            .unwrap_or(1),
        variables: object("requestVariables"),
        input: object("resolvedInput"),
    }
}

mod templates;

#[cfg(all(test, unix))]
mod tests;

#[cfg(test)]
#[path = "native/state_lease_tests.rs"]
mod state_lease_tests;
