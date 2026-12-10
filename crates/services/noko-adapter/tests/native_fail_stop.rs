#![cfg(target_os = "macos")]

use std::{
    env, fs,
    future::Future,
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
    pin::Pin,
    process::Command,
    sync::Arc,
    time::{Duration, SystemTime},
};

use noko_adapter::{NativeAdapter, NativeHostConfig, NativeLifecycle};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
};
use noko_sandbox::{
    AdmissionError, AdmissionPool, ContainerLimits, HostPaths, NetworkPolicy, SandboxBackend,
    SandboxIpcProfile, SandboxPolicy,
};
use noko_session::{AdapterFuture, NodePayload, ToolPolicy, ToolPolicyPreset};
use serde_json::{Value, json};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

const CHILD_ROOT: &str = "NOKO_TEST_NATIVE_FAIL_STOP_ROOT";
const WAIT: Duration = Duration::from_secs(2);

struct UnverifiedRunner;
impl ProcessRunner for UnverifiedRunner {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!("native adapter requires shutdown evidence")
    }

    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        assert!(spec.args.iter().any(|argument| argument == "/bin/cat"));
        Box::pin(async {
            ProcessReport {
                result: Ok(RunResult::default()),
                shutdown: ShutdownProof::Unverified,
                owner: None,
            }
        })
    }
}

struct Events;
impl AttemptEventSink for Events {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}

fn make_pool(root: &Path) -> AdmissionPool {
    AdmissionPool::new(&root.join("pool"), 1, WAIT, Duration::ZERO).unwrap()
}

fn adapter(
    root: &Path,
    pool: Arc<AdmissionPool>,
    lifecycle: Arc<NativeLifecycle>,
) -> NativeAdapter {
    NativeAdapter::new(NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/cat")),
        policy: SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: root.join("work"),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        },
        host: HostPaths {
            app_root: root.join("app"),
            owner_home: root.join("owner"),
            state_dir: root.join("state"),
        },
        container: None,
        container_limits: ContainerLimits::default(),
        pool,
        weight: 1,
        timeout: Duration::from_secs(3),
        runner: Arc::new(UnverifiedRunner),
        redactor: Redactor::new(),
        progress_event: Arc::new(|| ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: Value::Null,
            observed_at: SystemTime::now().into(),
        }),
        lifecycle,
    })
}

#[tokio::test]
async fn fail_stop_drop_child() {
    let Some(path) = env::var_os(CHILD_ROOT) else {
        return;
    };
    let root = PathBuf::from(path);
    let pool = Arc::new(make_pool(&root));
    let lifecycle = Arc::new(NativeLifecycle::default());
    let current = adapter(&root, pool.clone(), lifecycle.clone());
    let context = AttemptExecutionContext {
        session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
        step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
            .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: std::time::Duration::from_secs(1),
        events: Arc::new(Events),
    };
    let payload = NodePayload {
        input: json!({"stdin":"synthetic"}),
        tool_policy: ToolPolicy {
            preset: ToolPolicyPreset::Default,
        },
    };
    assert_eq!(
        current
            .execute_monitored(&payload, &context)
            .await
            .err()
            .unwrap()
            .0,
        "native shutdown unverified"
    );
    assert!(lifecycle.is_fenced());
    drop(current);
    drop(lifecycle);

    let other = adapter(&root, pool.clone(), Arc::new(NativeLifecycle::default()));
    assert_eq!(
        other
            .execute_monitored(&payload, &context)
            .await
            .err()
            .unwrap()
            .0,
        "native lifecycle unavailable"
    );
    assert_eq!(
        pool.acquire(
            1,
            Instant::now() + Duration::from_millis(40),
            &CancellationToken::new(),
        )
        .await
        .err(),
        Some(AdmissionError::TimedOut)
    );
}

#[tokio::test]
async fn dropped_fenced_lifecycle_remains_owned() {
    let base = Path::new("/tmp").canonicalize().unwrap();
    let root = base.join(format!("noko-native-fail-stop-{}", std::process::id()));
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    for name in ["app", "owner", "state", "work"] {
        fs::create_dir(root.join(name)).unwrap();
    }
    let output = Command::new(env::current_exe().unwrap())
        .args(["--exact", "fail_stop_drop_child"])
        .env_clear()
        .env(CHILD_ROOT, &root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "child test did not run: {}",
        String::from_utf8_lossy(&output.stdout)
    );
    assert_eq!(
        make_pool(&root)
            .acquire(1, Instant::now() + WAIT, &CancellationToken::new())
            .await
            .err(),
        Some(AdmissionError::Blocked(
            "admission slot requires shutdown recovery"
        ))
    );
    fs::remove_dir_all(root).unwrap();
}
