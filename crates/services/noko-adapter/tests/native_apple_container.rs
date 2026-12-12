#![forbid(unsafe_code)]

use noko_adapter::{NativeAdapter, NativeHostConfig, NativeLifecycle};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
};
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy, WorkflowContainer,
};
use noko_session::{AdapterFuture, NodePayload, ToolPolicy, ToolPolicyPreset};
use serde_json::{Value, json};
use std::{
    future::Future,
    path::Path,
    pin::Pin,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct RecordingRunner(Mutex<Vec<CommandSpec>>);
impl ProcessRunner for RecordingRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let mut result = RunResult::default();
            match spec.args.first().map(String::as_str) {
                Some("--version") => {
                    result.stdout =
                        b"container CLI version 9.9.9 (build: release, commit: x)\n".to_vec()
                }
                Some("image") => {
                    result.stdout =
                        include_bytes!("../../noko-sandbox/tests/fixtures/apple/image-inspect.json")
                            .to_vec()
                }
                Some("run") => {}
                Some("inspect") => {
                    result.stdout = serde_json::to_vec(&json!([{ "id": spec.args[1] }])).unwrap();
                }
                _ => {}
            }
            self.0.lock().unwrap().push(spec);
            Ok(result)
        })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            ProcessReport {
                result: self.run(spec, cancel).await,
                shutdown: ShutdownProof::ConfirmedStopped,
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
fn config(
    root: &Path,
    cli: &Path,
    runner: Arc<RecordingRunner>,
    lifecycle: Arc<NativeLifecycle>,
) -> NativeHostConfig {
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let work = root.join("work");
    for dir in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
        std::fs::create_dir_all(dir).unwrap();
    }
    for name in ["home", "tmp"] {
        std::fs::create_dir_all(host.state_dir.join(name)).unwrap();
    }
    std::fs::create_dir_all(work.join(".noko/plugins")).unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            cli.to_path_buf(),
            ["synthetic:local".into()],
        )
        .unwrap();
    let registry = ContainerRegistry::parse_toml(&format!(
        "[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath='{}'\n",
        cli.display()
    ))
    .unwrap();
    let env = DefaultContainerOverrides {
        profile: Some("fixture".into()),
        ..Default::default()
    };
    let sandbox = serde_json::from_value(json!({"backend":"container"})).unwrap();
    let container = match registry
        .resolve_workflow_sandbox(&sandbox, &env, &inventory)
        .unwrap()
        .unwrap()
    {
        WorkflowContainer::Resolved(value) => value,
        _ => panic!("resolved container required"),
    };
    NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/true")),
        policy: SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        },
        host,
        container: Some(container),
        container_limits: ContainerLimits::default(),
        pool: Arc::new(
            AdmissionPool::new(
                &root.join("pool"),
                1,
                Duration::from_secs(2),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        timeout: Duration::from_secs(3),
        runner,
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
    }
}
async fn execute(
    adapter: &NativeAdapter,
) -> Result<noko_session::NodeOutcome, noko_session::AdapterError> {
    let context = AttemptExecutionContext {
        session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
        step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
            .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: Duration::from_secs(1),
        events: Arc::new(Events),
    };
    let payload = NodePayload {
        input: json!({"stdin":"synthetic"}),
        tool_policy: ToolPolicy {
            preset: ToolPolicyPreset::Default,
        },
    };
    adapter.execute_monitored(&payload, &context).await
}
#[tokio::test]
async fn native_apple_without_admission_fails_closed() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let runner = Arc::new(RecordingRunner::default());
    let lifecycle = Arc::new(NativeLifecycle::default());
    let adapter = NativeAdapter::new(config(
        &root,
        Path::new("/usr/bin/true"),
        runner.clone(),
        lifecycle.clone(),
    ));
    assert_eq!(
        execute(&adapter).await.unwrap_err().0,
        "container execution failed"
    );
    assert!(runner.0.lock().unwrap().is_empty());
    assert!(!lifecycle.is_fenced());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn native_apple_admitted_dispatches_to_admitted_cli() {
    use noko_sandbox::{AppleCliConfig, AppleContainerAdmission, MountStagingCustody};
    use std::os::unix::fs::PermissionsExt;
    let cli_dir = tempfile::tempdir().unwrap();
    let libexec = cli_dir.path().canonicalize().unwrap().join("libexec");
    std::fs::create_dir(&libexec).unwrap();
    std::fs::create_dir(libexec.join("container-plugins")).unwrap();
    let cli_path = libexec.join("container");
    std::fs::copy("/usr/bin/true", &cli_path).unwrap();
    std::fs::set_permissions(&cli_path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let runner = Arc::new(RecordingRunner::default());
    let cli = AppleContainerAdmission::verify_cli(
        &AppleCliConfig {
            cli_path: cli_path.clone(),
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: true,
        },
        runner.as_ref(),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let lifecycle = Arc::new(NativeLifecycle::default());
    let cfg = config(&root, &cli_path, runner.clone(), lifecycle);
    let (custody, _) = MountStagingCustody::open(
        &cfg.host.app_root,
        &cli,
        runner.as_ref(),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
    let adapter = NativeAdapter::new(cfg).with_apple_admission(admission);
    execute(&adapter).await.unwrap();
    let calls = runner.0.lock().unwrap();
    let run = calls
        .iter()
        .find(|call| {
            !matches!(
                call.args.first().map(String::as_str),
                Some("--version" | "list" | "image")
            )
        })
        .expect("admitted CLI must receive a non-probe command");
    assert_eq!(run.path, cli_path);
    assert_eq!(run.args[0], "run");
    assert!(calls.iter().all(|call| call.path == cli_path));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn binding_apple_nodes_requires_admission_and_dispatches_both_forms() {
    use noko_adapter::{NativeBindError, bind_native_node, bind_native_node_with_apple_admission};
    use noko_sandbox::{AppleCliConfig, AppleContainerAdmission, MountStagingCustody};
    use std::os::unix::fs::PermissionsExt;

    for node in [
        json!({"nodeType":"container", "container":{"profile":"fixture", "command":["/bin/true"]}}),
        json!({"nodeType":"command", "command":{"executable":"/bin/true"}, "sandbox":{"backend":"container", "container":{"profile":"fixture"}}}),
    ] {
        let cli_dir = tempfile::tempdir().unwrap();
        let libexec = cli_dir.path().canonicalize().unwrap().join("libexec");
        std::fs::create_dir(&libexec).unwrap();
        std::fs::create_dir(libexec.join("container-plugins")).unwrap();
        let cli_path = libexec.join("container");
        std::fs::copy("/usr/bin/true", &cli_path).unwrap();
        std::fs::set_permissions(&cli_path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let runner = Arc::new(RecordingRunner::default());
        let cli = AppleContainerAdmission::verify_cli(
            &AppleCliConfig {
                cli_path: cli_path.clone(),
                allowed_versions: vec!["9.9.9".into()],
                trust_admin_group: true,
            },
            runner.as_ref(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let lifecycle = Arc::new(NativeLifecycle::default());
        let cfg = config(&root, &cli_path, runner.clone(), lifecycle.clone());
        std::fs::set_permissions(&cfg.host.app_root, std::fs::Permissions::from_mode(0o700))
            .unwrap();
        std::fs::write(
            cfg.host.app_root.join("containers.toml"),
            format!("[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath='{}'\n", cli_path.display()),
        ).unwrap();
        std::fs::set_permissions(
            cfg.host.app_root.join("containers.toml"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                cli_path.clone(),
                ["synthetic:local".into()],
            )
            .unwrap();
        let env = DefaultContainerOverrides::default();
        let unadmitted = config(&root, &cli_path, runner.clone(), lifecycle);
        let error = match bind_native_node(&node, unadmitted, &env, &inventory) {
            Ok(_) => panic!("Apple Container must require admission"),
            Err(error) => error,
        };
        assert_eq!(error, NativeBindError::AppleContainerUnsupported);
        let (custody, _) = MountStagingCustody::open(
            &cfg.host.app_root,
            &cli,
            runner.as_ref(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
        let adapter =
            bind_native_node_with_apple_admission(&node, cfg, &env, &inventory, admission).unwrap();
        execute(&adapter).await.unwrap();
        let calls = runner.0.lock().unwrap();
        assert!(
            calls
                .iter()
                .any(|call| call.path == cli_path
                    && call.args.first().is_some_and(|arg| arg == "run"))
        );
        assert!(calls.iter().all(|call| call.path == cli_path));
    }
}
