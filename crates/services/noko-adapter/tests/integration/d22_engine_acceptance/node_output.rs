//! A container node's output limits, from the adapter through the real engine.
use noko_adapter::{
    LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport, NativeAdapter,
    NativeHostConfig, NativeLifecycle, OwnedLinuxBrokerPort,
};
use noko_procrun::{CommandSpec, ShutdownProof, SystemProcessRunner};
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptEventSink, AttemptExecutionContext, MonitoredStdioExecutor, ObservedBackendEvent,
    agent::STEP_INPUT_KEY,
};
use noko_sandbox::{
    AdmissionPool, ContainerLimits, ContainerRuntime, HostPaths, MAX_STDIO_STDOUT,
    ResolvedContainer, SandboxPolicy,
    mount_broker::{HostEngineConfig, HostNativeGrant, HostStageProvision},
    validate_sandbox_policy,
};
use noko_session::{
    AdapterFuture, NodePayload, SessionEnvelope, StepEnvelope, ToolPolicy, ToolPolicyPreset,
};
use serde_json::{Value, json};
use std::{
    fs,
    future::Future,
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

const LARGE_INPUT: usize = 2 * 1024 * 1024;
const LARGE_RECORD: usize = 4 * 1024 * 1024;

enum Expectation {
    Data(usize),
    Failure(&'static str),
}

struct Scenario {
    name: String,
    script: String,
    variables: Value,
    expectation: Expectation,
}

/// A shell command writing one JSONL record holding `length` bytes of data.
fn record(length: usize) -> String {
    format!(r#"printf '{{"data":"'; head -c {length} /dev/zero | tr '\0' x; printf '"}}\n'"#)
}

impl Scenario {
    fn from_env() -> Self {
        let name = std::env::var("NOKO_D22_OUTPUT_SCENARIO").expect("NOKO_D22_OUTPUT_SCENARIO");
        let drain = |rest: String| format!("cat >/dev/null; {rest}");
        let mut variables = json!({});
        let (script, expectation) = match name.as_str() {
            "63k" => (drain(record(63 * 1024)), Expectation::Data(63 * 1024)),
            "65k" => (drain(record(65 * 1024)), Expectation::Data(65 * 1024)),
            "stderr-over" => (
                drain(format!(
                    "{}; head -c 100000 /dev/zero >&2",
                    record(65 * 1024)
                )),
                Expectation::Data(65 * 1024),
            ),
            "stdout-over" => (
                drain(record(usize::try_from(MAX_STDIO_STDOUT).unwrap() + 100)),
                Expectation::Failure("stdout exceeded"),
            ),
            "total-over" => (
                drain("exec cat /dev/zero".into()),
                Expectation::Failure("container execution failed"),
            ),
            "large-stdin" => {
                variables = json!({"large": "x".repeat(LARGE_INPUT)});
                (
                    // Output comes first, so input and output are in flight together.
                    format!(
                        r#"{}; test "$(wc -c)" -gt {LARGE_INPUT}"#,
                        record(LARGE_RECORD)
                    ),
                    Expectation::Data(LARGE_RECORD),
                )
            }
            value => panic!("unsupported output scenario: {value}"),
        };
        Self {
            name,
            script,
            variables,
            expectation,
        }
    }
}

/// Binds the staged grant at dispatch, when the stdin envelope is first known.
struct StagedPort {
    provision: Mutex<Option<HostStageProvision>>,
    principal: UnixStream,
}
impl LinuxBrokerPort for StagedPort {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        let provision = self.provision.lock().unwrap().take().expect("one dispatch");
        let approved = validate_sandbox_policy(request.policy, request.host).unwrap();
        let grant = HostNativeGrant::new(
            provision,
            request.target.clone(),
            request.engine.clone(),
            &request.command,
            &approved,
            request.limits,
        )
        .unwrap_or_else(|failure| panic!("binding staged grant failed: {}", failure.error));
        let port = OwnedLinuxBrokerPort::new(grant, self.principal.try_clone().unwrap());
        Box::pin(async move {
            let report = port.execute(request).await;
            assert_eq!(report.shutdown, ShutdownProof::ConfirmedStopped);
            assert!(port.take_recovery().is_empty());
            report
        })
    }
}

struct Sink;
impl AttemptEventSink for Sink {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}

/// Host inputs prepared by the staging fixture.
pub(super) struct Staged {
    pub provision: HostStageProvision,
    pub principal: UnixStream,
    pub target: ResolvedContainer,
    pub runtime: ContainerRuntime,
    pub runner: PathBuf,
    pub engine: Arc<HostEngineConfig>,
    pub policy: SandboxPolicy,
    pub host: HostPaths,
}

/// Run the selected scenario as a container node and verify container removal.
pub(super) async fn run(staged: Staged, journal: &Path) {
    let scenario = Scenario::from_env();
    let state = tempfile::tempdir_in("/tmp").unwrap();
    let pool = AdmissionPool::new(
        &state.path().canonicalize().unwrap().join("pool"),
        1,
        Duration::from_secs(2),
        Duration::ZERO,
    )
    .unwrap();
    let lifecycle = Arc::new(NativeLifecycle::default());
    let script = scenario.script;
    let broker = LinuxBroker::new(
        staged.engine,
        staged.runtime,
        staged.runner,
        Arc::new(StagedPort {
            provision: Mutex::new(Some(staged.provision)),
            principal: staged.principal,
        }),
    )
    .unwrap();
    let adapter = NativeAdapter::new(NativeHostConfig {
        command: Arc::new(move || {
            let mut command = CommandSpec::new("/bin/sh");
            command.args = vec!["-c".into(), script.clone()];
            command
        }),
        policy: staged.policy,
        host: staged.host,
        container: Some(staged.target),
        container_limits: ContainerLimits::default(),
        pool: Arc::new(pool),
        weight: 1,
        timeout: Duration::from_secs(60),
        runner: Arc::new(SystemProcessRunner),
        redactor: Redactor::new(),
        progress_event: Arc::new(|| ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: Value::Null,
            observed_at: SystemTime::now().into(),
        }),
        lifecycle: lifecycle.clone(),
    })
    .with_linux_broker(Arc::new(broker));
    let payload = NodePayload {
        input: json!({STEP_INPUT_KEY: {"requestVariables": scenario.variables}}),
        tool_policy: ToolPolicy {
            preset: ToolPolicyPreset::Default,
        },
    };
    let context = AttemptExecutionContext {
        session_envelope: serde_json::from_value::<SessionEnvelope>(json!({"sessionId":"session"}))
            .unwrap(),
        step_envelope: serde_json::from_value::<StepEnvelope>(
            json!({"executionId":"attempt","stepId":"node"}),
        )
        .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: Duration::from_secs(10),
        events: Arc::new(Sink),
    };
    let outcome = adapter.execute_stdio_monitored(&payload, &context).await;
    let summary = match (scenario.expectation, outcome) {
        (Expectation::Data(length), Ok(outcome)) => {
            let actual = outcome.output["data"].as_str().map(str::len);
            assert_eq!(actual, Some(length));
            format!("ok data-length={length}")
        }
        (Expectation::Failure(message), Err(error)) => {
            assert!(error.0.contains(message), "unexpected error: {}", error.0);
            format!("error {message}")
        }
        (_, Ok(_)) => panic!("expected the node to fail"),
        (_, Err(error)) => panic!("expected the node to succeed: {}", error.0),
    };
    assert!(!lifecycle.is_fenced());
    assert_removed(journal);
    println!("scenario={} result={summary}", scenario.name);
}

/// The journal records the absence of exactly the created container.
fn assert_removed(journal: &Path) {
    let read = |prefix: &str| -> Value {
        let path = fs::read_dir(journal)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| {
                path.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with(prefix)
            })
            .unwrap_or_else(|| panic!("missing {prefix} record"));
        serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
    };
    let identity = read("container-");
    let id = identity["container"].as_str().expect("full container ID");
    assert_eq!(id.len(), 64);
    assert_eq!(read("absent-")["container"].as_str(), Some(id));
}
