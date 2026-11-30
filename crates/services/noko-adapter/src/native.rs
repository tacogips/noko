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
    AdmissionLease, AdmissionPool, ContainerLimits, HostPaths, OciRunError, ResolvedContainer,
    SandboxBackend, SandboxPolicy, WorkflowContainer,
};
use noko_session::{
    AdapterError, AdapterFuture, ExecutionId, NodeOutcome, NodePayload, ToolPolicyPreset,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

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
    #[cfg(unix)]
    resources: Vec<noko_procrun::ProcessResources>,
    container_owner: Option<OciRunError>,
}

/// Retains admission and backend owners when shutdown cannot be verified.
#[derive(Default)]
pub struct NativeLifecycle {
    state: Mutex<State>,
}

impl NativeLifecycle {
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
}
impl NativeAdapter {
    #[must_use]
    pub fn new(config: NativeHostConfig) -> Self {
        Self { config }
    }

    async fn execute(
        &self,
        payload: &NodePayload,
        ctx: &AttemptExecutionContext,
    ) -> Result<NodeOutcome, AdapterError> {
        if payload.tool_policy.preset != ToolPolicyPreset::Default {
            return Err(AdapterError("unsupported tool policy".into()));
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
                SandboxBackend::Seatbelt => noko_sandbox::run_seatbelt(
                    &self.config.policy,
                    &self.config.host,
                    spec,
                    &runner,
                    ctx.cancel.clone(),
                )
                .await
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Bubblewrap => noko_sandbox::run_bubblewrap(
                    &self.config.policy,
                    &self.config.host,
                    spec,
                    &runner,
                    ctx.cancel.clone(),
                )
                .await
                .map_err(|_| AdapterError("native sandbox execution failed".into())),
                SandboxBackend::Auto => {
                    #[cfg(target_os = "macos")]
                    {
                        noko_sandbox::run_seatbelt(
                            &self.config.policy,
                            &self.config.host,
                            spec,
                            &runner,
                            ctx.cancel.clone(),
                        )
                        .await
                        .map_err(|_| AdapterError("native sandbox execution failed".into()))
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        noko_sandbox::run_bubblewrap(
                            &self.config.policy,
                            &self.config.host,
                            spec,
                            &runner,
                            ctx.cancel.clone(),
                        )
                        .await
                        .map_err(|_| AdapterError("native sandbox execution failed".into()))
                    }
                }
                SandboxBackend::Container => match &self.config.container {
                    Some(resolved) => {
                        let decision = WorkflowContainer::Resolved(resolved.clone());
                        match noko_sandbox::run_workflow_container(
                            &decision,
                            &self.config.policy,
                            &self.config.host,
                            self.config.container_limits,
                            spec,
                            &runner,
                            ctx.cancel.clone(),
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

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use noko_procrun::{ProcessReport, SystemProcessRunner};
    use noko_runner::dispatch::{AttemptEventSink, ObservedBackendEvent};
    use noko_sandbox::{NetworkPolicy, SandboxIpcProfile};
    use noko_session::{SessionEnvelope, StepEnvelope, ToolPolicy};
    use serde_json::json;
    use std::{
        collections::HashMap,
        fs,
        path::PathBuf,
        sync::atomic::{AtomicUsize, Ordering},
    };

    mod binding_tests;

    static NEXT: AtomicUsize = AtomicUsize::new(0);
    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let path = PathBuf::from("/tmp").join(format!(
                "noko-native-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            Self(path.canonicalize().unwrap())
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    struct Sink;
    impl AttemptEventSink for Sink {
        fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            Box::pin(async { Ok(()) })
        }
    }
    fn ctx() -> AttemptExecutionContext {
        AttemptExecutionContext {
            session_envelope: serde_json::from_value::<SessionEnvelope>(
                json!({"sessionId":"session"}),
            )
            .unwrap(),
            step_envelope: serde_json::from_value::<StepEnvelope>(
                json!({"executionId":"attempt","stepId":"node"}),
            )
            .unwrap(),
            cancel: CancellationToken::new(),
            events: Arc::new(Sink),
        }
    }
    fn payload(input: &str) -> NodePayload {
        NodePayload {
            input: json!({"stdin":input}),
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::Default,
            },
        }
    }
    fn adapter(f: &Fixture, runner: Arc<dyn ProcessRunner>) -> NativeAdapter {
        let root = &f.0;
        let host = HostPaths {
            app_root: root.join("app"),
            owner_home: root.join("owner"),
            state_dir: root.join("state"),
        };
        let work = root.join("work");
        for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
            fs::create_dir(path).unwrap();
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            credential_paths: vec![],
            environment: HashMap::new(),
        };
        let pool = Arc::new(
            AdmissionPool::new(
                &root.join("pool"),
                1,
                Duration::from_secs(2),
                Duration::ZERO,
            )
            .unwrap(),
        );
        let mut redactor = Redactor::new();
        redactor.register_secret("invented-secret");
        NativeAdapter::new(NativeHostConfig {
            command: Arc::new(|| CommandSpec::new("/bin/cat")),
            policy,
            host,
            container: None,
            container_limits: ContainerLimits::default(),
            pool,
            weight: 1,
            timeout: Duration::from_secs(3),
            runner,
            redactor,
            progress_event: Arc::new(|| ObservedBackendEvent {
                kind: String::new(),
                is_heartbeat: false,
                backend_session_id: None,
                streamed_text_delta: None,
                payload: serde_json::Value::Null,
                observed_at: SystemTime::now().into(),
            }),
            lifecycle: Arc::new(NativeLifecycle::default()),
        })
    }
    struct Mock {
        proof: ShutdownProof,
    }
    impl ProcessRunner for Mock {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            unreachable!()
        }
        fn run_with_shutdown<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
            assert!(!spec.inherit_env);
            assert!(spec.output_limit.is_some_and(|limit| limit <= MAX_IO));
            assert!(spec.args.iter().any(|arg| arg == "/bin/cat"));
            Box::pin(async move {
                if let Some(callback) = spec.on_chunk {
                    callback(noko_procrun::StreamKind::Stdout, b"invented-secret");
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                ProcessReport {
                    result: Ok(RunResult {
                        stdout: b"invented-secret".to_vec(),
                        ..RunResult::default()
                    }),
                    shutdown: self.proof,
                    owner: None,
                }
            })
        }
    }
    #[tokio::test]
    async fn mocked_sandbox_output_is_redacted_and_lease_released() {
        let f = Fixture::new();
        let adapter = adapter(
            &f,
            Arc::new(Mock {
                proof: ShutdownProof::ConfirmedStopped,
            }),
        );
        let result = adapter
            .execute_monitored(&payload("input"), &ctx())
            .await
            .unwrap();
        assert_eq!(result.output["stdout"], "[REDACTED]");
        assert!(!adapter.config.lifecycle.is_fenced());
        assert!(
            adapter
                .config
                .pool
                .acquire(
                    1,
                    tokio::time::Instant::now() + Duration::from_secs(1),
                    &CancellationToken::new()
                )
                .await
                .is_ok()
        );
    }
    #[tokio::test]
    async fn unverified_backend_is_fenced_and_cannot_run_again() {
        let f = Fixture::new();
        let adapter = adapter(
            &f,
            Arc::new(Mock {
                proof: ShutdownProof::Unverified,
            }),
        );
        let context = ctx();
        assert!(
            adapter
                .execute_monitored(&payload("input"), &context)
                .await
                .is_err()
        );
        assert!(adapter.config.lifecycle.is_fenced());
        assert!(
            adapter
                .execute_monitored(&payload("input"), &context)
                .await
                .is_err()
        );
        assert!(
            adapter
                .config
                .pool
                .acquire(
                    1,
                    tokio::time::Instant::now() + Duration::from_millis(50),
                    &CancellationToken::new()
                )
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn real_sandboxed_cat_accepts_stdio_and_redacts_output() {
        let f = Fixture::new();
        let adapter = adapter(&f, Arc::new(SystemProcessRunner));
        let result = adapter
            .execute_stdio_monitored(&payload("invented-secret"), &ctx())
            .await
            .unwrap();
        assert_eq!(result.output["stdout"], "[REDACTED]");
        assert_eq!(result.output["exitCode"], 0);
    }

    struct RecordingSink(Mutex<Vec<ObservedBackendEvent>>);
    impl AttemptEventSink for RecordingSink {
        fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            self.0.lock().unwrap().push(event);
            Box::pin(async { Ok(()) })
        }
    }
    #[tokio::test]
    async fn live_progress_is_redacted_and_keeps_host_identity() {
        let f = Fixture::new();
        let mut adapter = adapter(
            &f,
            Arc::new(Mock {
                proof: ShutdownProof::ConfirmedStopped,
            }),
        );
        adapter.config.progress_event = Arc::new(|| ObservedBackendEvent {
            kind: "ignored".into(),
            is_heartbeat: true,
            backend_session_id: Some(
                noko_session::BackendSessionId::new("native-session").unwrap(),
            ),
            streamed_text_delta: Some("invented-secret".into()),
            payload: json!("invented-secret"),
            observed_at: SystemTime::now().into(),
        });
        let sink = Arc::new(RecordingSink(Mutex::new(Vec::new())));
        let mut context = ctx();
        context.events = sink.clone();
        adapter
            .execute_monitored(&payload("input"), &context)
            .await
            .unwrap();
        let events = sink.0.lock().unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, "output");
        assert!(!events[0].is_heartbeat);
        assert_eq!(
            events[0].backend_session_id.as_ref().unwrap().as_str(),
            "native-session"
        );
        assert!(events[0].streamed_text_delta.is_none());
        assert!(events[0].payload.is_null());
    }

    struct CancelRunner(Arc<tokio::sync::Notify>);
    impl ProcessRunner for CancelRunner {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            unreachable!()
        }
        fn run_with_shutdown<'a>(
            &'a self,
            _: CommandSpec,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
            Box::pin(async move {
                self.0.notify_one();
                cancel.cancelled().await;
                ProcessReport {
                    result: Err(ProcrunError::Cancelled),
                    shutdown: ShutdownProof::ConfirmedStopped,
                    owner: None,
                }
            })
        }
    }
    #[tokio::test]
    async fn cancellation_releases_lease_only_after_confirmed_shutdown() {
        let f = Fixture::new();
        let entered = Arc::new(tokio::sync::Notify::new());
        let adapter = adapter(&f, Arc::new(CancelRunner(entered.clone())));
        let context = ctx();
        let input = payload("input");
        let work = adapter.execute_monitored(&input, &context);
        let cancel = async {
            entered.notified().await;
            context.cancel.cancel();
        };
        let (result, ()) = tokio::join!(work, cancel);
        assert!(result.is_err());
        assert!(!adapter.config.lifecycle.is_fenced());
        assert!(
            adapter
                .config
                .pool
                .acquire(
                    1,
                    tokio::time::Instant::now() + Duration::from_secs(1),
                    &CancellationToken::new()
                )
                .await
                .is_ok()
        );
    }

    #[tokio::test]
    async fn resolved_container_route_fails_closed_on_unsupported_platform() {
        use noko_sandbox::{ContainerInventory, ContainerRegistry, ContainerRuntime, EnvMap};
        let f = Fixture::new();
        let mut adapter = adapter(
            &f,
            Arc::new(Mock {
                proof: ShutdownProof::ConfirmedStopped,
            }),
        );
        let registry = ContainerRegistry::parse_toml("[profiles.default-local]\nruntime='docker'\nimage='workflow:invented'\nrunnerPath='/usr/bin/docker'\n").unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::Docker,
                PathBuf::from("/usr/bin/docker"),
                ["workflow:invented".to_owned()],
            )
            .unwrap();
        let sandbox: noko_workflow::instance::sandbox::Sandbox =
            serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
        let env = EnvMap::from([(
            "NOKO_DEFAULT_CONTAINER_PROFILE".into(),
            "default-local".into(),
        )]);
        let decision = registry
            .resolve_workflow_sandbox(&sandbox, &env, &inventory)
            .unwrap()
            .unwrap();
        let WorkflowContainer::Resolved(resolved) = decision else {
            panic!("resolved container expected")
        };
        adapter.config.container = Some(resolved);
        adapter.config.policy.backend = SandboxBackend::Container;
        assert!(
            adapter
                .execute_monitored(&payload("input"), &ctx())
                .await
                .is_err()
        );
        assert!(!adapter.config.lifecycle.is_fenced());
        assert!(
            adapter
                .config
                .pool
                .acquire(
                    1,
                    tokio::time::Instant::now() + Duration::from_secs(1),
                    &CancellationToken::new()
                )
                .await
                .is_ok()
        );
    }

    #[tokio::test]
    async fn abruptly_dropped_attempt_retains_child_and_lease() {
        let f = Fixture::new();
        let mut adapter = adapter(&f, Arc::new(SystemProcessRunner));
        adapter.config.command = Arc::new(|| {
            let mut command = CommandSpec::new("/bin/sleep");
            command.args.push("30".into());
            command
        });
        let context = ctx();
        let input = payload("");
        let mut work = adapter.execute_monitored(&input, &context);
        tokio::select! {
            _ = &mut work => panic!("sleep should remain active"),
            () = tokio::time::sleep(Duration::from_millis(100)) => {}
        }
        drop(work);
        let owner = {
            let state = adapter.config.lifecycle.state.lock().unwrap();
            assert!(state.busy);
            assert!(state.lease.is_some());
            assert_eq!(state.process_owners.len(), 1);
            state.process_owners[0].clone()
        };
        owner.stop_and_wait().await.unwrap();
        {
            let mut state = adapter.config.lifecycle.state.lock().unwrap();
            state.proof = Some(ShutdownProof::ConfirmedStopped);
            state.process_owners.clear();
        }
        adapter.finish().unwrap();
        assert!(
            adapter
                .config
                .pool
                .acquire(
                    1,
                    tokio::time::Instant::now() + Duration::from_secs(1),
                    &CancellationToken::new()
                )
                .await
                .is_ok()
        );
    }

    #[test]
    fn published_container_pins_and_identity_remain_host_owned() {
        let lifecycle = Arc::new(NativeLifecycle::default());
        lifecycle.state.lock().unwrap().busy = true;
        let backend = SystemProcessRunner;
        let runner = TrackedRunner {
            inner: &backend,
            lifecycle: lifecycle.clone(),
        };
        let file: std::os::fd::OwnedFd = std::fs::File::open("/dev/null").unwrap().into();
        let resources = noko_procrun::ProcessResources::named(vec![file], "container-test".into());
        runner.retain_resources(resources.clone());
        drop(resources);
        let retained = lifecycle.state.lock().unwrap().resources[0].clone();
        assert_eq!(retained.identity(), Some("container-test"));
        assert!(retained.descriptors()[0].try_clone().is_ok());
        runner.release_resources(&retained);
        let mut state = lifecycle.state.lock().unwrap();
        assert!(state.resources.is_empty());
        state.busy = false;
    }
}
