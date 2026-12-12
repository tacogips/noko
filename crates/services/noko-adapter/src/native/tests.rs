#![forbid(unsafe_code)]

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
#[cfg(target_os = "linux")]
mod broker_tests;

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
        session_envelope: serde_json::from_value::<SessionEnvelope>(json!({"sessionId":"session"}))
            .unwrap(),
        step_envelope: serde_json::from_value::<StepEnvelope>(
            json!({"executionId":"attempt","stepId":"node"}),
        )
        .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: std::time::Duration::from_secs(1),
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
        backend: if cfg!(target_os = "linux") {
            SandboxBackend::Bubblewrap
        } else {
            SandboxBackend::Seatbelt
        },
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work,
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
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

fn is_bubblewrap_probe(spec: &CommandSpec) -> bool {
    if cfg!(target_os = "linux")
        && (spec.path == std::path::Path::new("/usr/bin/bwrap")
            || spec.path == std::path::Path::new("/bin/bwrap"))
        && spec.args == ["--version"]
    {
        assert!(!spec.inherit_env);
        assert_eq!(spec.output_limit, Some(4096));
        true
    } else {
        false
    }
}

fn probe_report() -> ProcessReport {
    ProcessReport {
        result: Ok(RunResult {
            stdout: b"bubblewrap 0.13.1\n".to_vec(),
            ..RunResult::default()
        }),
        shutdown: ShutdownProof::ConfirmedStopped,
        owner: None,
    }
}

#[cfg(not(target_os = "linux"))]
fn fixture_system_runner() -> Arc<dyn ProcessRunner> {
    Arc::new(SystemProcessRunner)
}

// Keep process ownership and stdio real while simulating the Bubblewrap boundary.
// Only the fixed synthetic commands in these tests are dispatched directly.
#[cfg(target_os = "linux")]
struct FixtureSystemRunner;
#[cfg(target_os = "linux")]
fn fixture_system_runner() -> Arc<dyn ProcessRunner> {
    Arc::new(FixtureSystemRunner)
}
#[cfg(target_os = "linux")]
impl ProcessRunner for FixtureSystemRunner {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_owner<'a>(
        &'a self,
        mut spec: CommandSpec,
        cancel: CancellationToken,
        observer: Arc<dyn Fn(UnverifiedProcess) + Send + Sync>,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        if is_bubblewrap_probe(&spec) {
            return Box::pin(async { probe_report() });
        }
        let separator = spec
            .args
            .iter()
            .position(|arg| arg == "--")
            .expect("Bubblewrap command separator");
        let command = spec.args.split_off(separator + 1);
        let cat = fs::canonicalize("/bin/cat").unwrap();
        let sleep = fs::canonicalize("/bin/sleep").unwrap();
        assert!(
            (command.len() == 1 && std::path::Path::new(&command[0]) == cat)
                || (command.len() == 2
                    && std::path::Path::new(&command[0]) == sleep
                    && command[1] == "45")
        );
        spec.path = PathBuf::from(&command[0]);
        spec.args = command[1..].to_vec();
        spec.extra_files.clear();
        Box::pin(async move {
            SystemProcessRunner
                .run_with_owner(spec, cancel, observer)
                .await
        })
    }
}

struct Mock {
    proof: ShutdownProof,
}

// Deliberately unverified shutdown permanently quarantines its process. Run such
// tests in a child so that the real fail-stop state cannot affect other tests.
fn run_quarantine_test_in_child(name: &str) {
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--ignored", "--nocapture"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "isolated quarantine test failed: {}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "isolated quarantine test did not run: {}",
        String::from_utf8_lossy(&output.stdout)
    );
}

#[test]
fn unverified_backend_is_fenced_and_cannot_run_again() {
    run_quarantine_test_in_child("native::tests::unverified_backend_quarantines_child");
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
        if is_bubblewrap_probe(&spec) {
            return Box::pin(async { probe_report() });
        }
        assert!(!spec.inherit_env);
        assert!(spec.output_limit.is_some_and(|limit| limit <= MAX_IO));
        if cfg!(target_os = "linux") {
            let separator = spec.args.iter().position(|arg| arg == "--").unwrap();
            assert_eq!(spec.args.len(), separator + 2);
            assert_eq!(
                PathBuf::from(&spec.args[separator + 1]),
                fs::canonicalize("/bin/cat").unwrap()
            );
        } else {
            assert_eq!(spec.args.last().map(String::as_str), Some("/bin/cat"));
        }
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
#[ignore = "parent unverified_backend_is_fenced_and_cannot_run_again runs this in a child with --ignored"]
async fn unverified_backend_quarantines_child() {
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
async fn cat_accepts_stdio_and_redacts_output() {
    let f = Fixture::new();
    let adapter = adapter(&f, fixture_system_runner());
    // `cat` publishes the invocation line it was given as its one record.
    let mut node = payload("ignored");
    node.input[STEP_INPUT_KEY] = json!({"workflowId":"flow","nodeId":"echo","executionIndex":3,
        "requestVariables":{"token":"invented-secret"},"resolvedInput":{"upstream":1}});
    let result = adapter
        .execute_stdio_monitored(&node, &ctx())
        .await
        .unwrap();
    assert_eq!(
        result.output,
        json!({"workflowId":"flow","workflowExecutionId":"session","stepId":"node",
            "nodeId":"echo","executionIndex":3,"nodeType":"command",
            "variables":{"token":"[REDACTED]"},"input":{"upstream":1},"availableMemories":[]})
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn synthetic_scripts_follow_riela_framing() {
    let script = |text: &'static str| {
        let f = Fixture::new();
        let mut adapter = adapter(&f, fixture_system_runner());
        adapter.config.command = Arc::new(move || {
            let mut spec = CommandSpec::new("/bin/sh");
            spec.args = vec!["-c".into(), text.into()];
            spec
        });
        (f, adapter)
    };
    let run = |text: &'static str| async move {
        let (_fixture, adapter) = script(text);
        adapter
            .execute_stdio_monitored(&payload(""), &ctx())
            .await
            .map(|outcome| outcome.output)
            .map_err(|error| error.to_string())
    };
    assert_eq!(
        run(r#"echo noise >&2; echo; echo '{"when":{"done":true},"payload":{"a":1}}'"#).await,
        Ok(json!({"when":{"done":true},"payload":{"a":1}}))
    );
    assert_eq!(
        run(r#"printf '{"id":"%s"}' "$RIELA_NODE_ID""#).await,
        Ok(json!({"id":"node"}))
    );
    assert_eq!(run("exit 0").await, Ok(no_output()));
    // A script cannot forge that completion.
    let forged = run(r#"echo '{"$nokoStdioNoOutput":true}'"#)
        .await
        .unwrap_err();
    assert!(forged.contains("reserved key"), "{forged}");
    // More than the raw capture limit of 64 KiB is still one whole record.
    let large = run(r#"printf '{"v":"%0200000d"}\n' 0"#).await.unwrap();
    assert_eq!(large["v"].as_str().map(str::len), Some(200_000));
    // So is a node whose stderr overflows its retained bound.
    assert_eq!(
        run(r#"printf '%0200000d' 0 >&2; echo '{}'"#).await,
        Ok(json!({}))
    );
    for (text, message) in [
        ("echo plain", "command node stdout must contain valid JSONL"),
        ("echo '{}'; echo '{}'", "at most one JSONL output record"),
        ("echo '[]'", "top-level JSON object"),
        ("printf '%09000000d' 0", "exceeded the 8388608 byte limit"),
        (
            r#"echo '{"partial":true}'; echo invented-secret >&2; exit 7"#,
            "command node 'node' failed with exit code 7: [REDACTED]",
        ),
    ] {
        let error = run(text).await.unwrap_err();
        assert!(error.contains(message), "{text}: {error}");
    }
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
        backend_session_id: Some(noko_session::BackendSessionId::new("native-session").unwrap()),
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
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        if is_bubblewrap_probe(&spec) {
            return Box::pin(async { probe_report() });
        }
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
    tokio::pin!(work);
    tokio::select! {
        result = &mut work => panic!("fixture exited before runner started: {result:?}"),
        result = tokio::time::timeout(Duration::from_secs(2), entered.notified()) => {
            result.expect("timed out waiting for cancellation runner");
        }
    }
    context.cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(2), &mut work)
        .await
        .expect("timed out waiting for cancellation shutdown");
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

// Linux serves a resolved route without mounts (D-P11-LINUX-MOUNTLESS).
#[cfg(not(target_os = "linux"))]
#[tokio::test]
async fn resolved_container_route_fails_closed_on_unsupported_platform() {
    use noko_sandbox::{
        ContainerInventory, ContainerRegistry, ContainerRuntime, DefaultContainerOverrides,
        WorkflowContainer,
    };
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
    let env = DefaultContainerOverrides {
        profile: Some("default-local".into()),
        ..Default::default()
    };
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
    let mut adapter = adapter(&f, fixture_system_runner());
    adapter.config.command = Arc::new(|| {
        let mut command = CommandSpec::new("/bin/sleep");
        command.args.push("45".into());
        command
    });
    let context = ctx();
    let input = payload("");
    let mut work = adapter.execute_monitored(&input, &context);
    let started = async {
        loop {
            if !adapter
                .config
                .lifecycle
                .state
                .lock()
                .unwrap()
                .process_owners
                .is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    let readiness = tokio::select! {
        result = &mut work => panic!("sleep exited before starting: {result:?}"),
        result = tokio::time::timeout(Duration::from_secs(30), started) => result,
    };
    drop(work);
    if readiness.is_err() {
        let owners = adapter
            .config
            .lifecycle
            .state
            .lock()
            .unwrap()
            .process_owners
            .clone();
        for owner in owners {
            owner.stop_and_wait().await.unwrap();
        }
        panic!("timed out waiting for child ownership");
    }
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
