#![forbid(unsafe_code)]

use crate::builtin_execution::*;
use noko_adapter::workflow_plugin::data::DataConfig;
use noko_plugin::{lifecycle::PluginAdmission, manifest::Platform};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_publicweb::{
    browser::{BrowserError, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_session::{AdapterError, PluginExecutionRequest};
use noko_workflow::{model::WorkflowDefinition, plugin::AuthorizedPluginTarget};
use serde_json::{Value, json};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Dummy;
impl DataConfigProvider for Dummy {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        unreachable!()
    }
}
impl WorkflowCommand for Dummy {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoBrowser;
impl BrowserBridge for NoBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        unreachable!()
    }
}
struct Synthetic {
    started: tokio::sync::Notify,
    release: tokio::sync::Notify,
    invocations: std::sync::atomic::AtomicUsize,
}
impl ProcessRunner for Synthetic {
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
        self.invocations
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Box::pin(async move {
            assert!(!spec.inherit_env);
            assert!(spec.deadline.is_some());
            self.started.notify_one();
            let result = tokio::select! {
                () = cancel.cancelled() => Err(ProcrunError::Cancelled),
                () = self.release.notified() => Ok(RunResult { stdout: b"synthetic".to_vec(), stdout_retained_bytes: 9, ..Default::default() }),
            };
            ProcessReport {
                result,
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
fn fixture() -> (
    tempfile::TempDir,
    ServerBuiltinHost<NoNetwork, NoBrowser>,
    Arc<Synthetic>,
    PathBuf,
) {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let exe = root.join("synthetic-executable");
    std::fs::write(&exe, b"fixture").unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    ));
    let runner = Arc::new(Synthetic {
        started: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
        invocations: std::sync::atomic::AtomicUsize::new(0),
    });
    let launch_root = root.clone();
    let grant = CommandGrant {
        executables: [exe.clone()].into(),
        working_roots: vec![root.clone()],
        base_directory: root.clone(),
        env_allowlist: ["SAFE".into()].into(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(2),
        weight: 1,
    };
    let ports = BuiltinPorts {
        root: root.clone(),
        grants: [(
            ("origin".into(), WorkflowId::new("flow").unwrap()),
            WorkflowGrants {
                command: Some(grant),
                ..Default::default()
            },
        )]
        .into(),
        command: Some(CommandPorts {
            media_runner: None,
            runner: runner.clone(),
            pool: Arc::new(
                noko_sandbox::AdmissionPool::new(
                    &root.join("admission"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
        }),
        data_config: Arc::new(Dummy),
        store,
        clock: Arc::new(noko_clock::SystemClock),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new(move || PluginLaunchHost {
            app_root: launch_root.clone(),
            owner_home: launch_root.clone(),
            worker_executable: launch_root.join("unused"),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Dummy),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(2),
    };
    (temp, ServerBuiltinHost::new(ports).unwrap(), runner, exe)
}
fn workflow() -> ValidatedWorkflow {
    ValidatedWorkflow {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"flow","nodes":[]})).unwrap(),
        )
        .unwrap(),
        steps: vec![],
        dynamic_child_step_budget: None,
    }
}

#[test]
fn configured_apple_say_grant_is_rejected_on_non_macos() {
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let output_root = root.join("media-output");
    std::fs::create_dir(&output_root).unwrap();
    let grants = host.ports.grants.values_mut().next().unwrap();
    grants.command = None;
    grants.media = Some(MediaGrant {
        output_root,
        max_input_bytes: 1024,
        artifacts: Default::default(),
        providers: Default::default(),
        apple: Some(AppleTtsConfig),
        command: None,
        tools: None,
        default_provider: None,
        timeout: Duration::from_secs(2),
    });
    assert!(grants.media.as_ref().unwrap().valid());
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "origin".into())].into());
    let rejection = match host.bind_persona(&workflow(), None) {
        Ok(_) => panic!("Apple grant accepted on non-macOS"),
        Err(rejection) => rejection,
    };
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(
        rejection.message,
        "Trusted built-in configuration unavailable"
    );
}

struct BindFixture;

impl noko_runner::dispatch::MonitoredStdioExecutor for BindFixture {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        unreachable!()
    }
}
impl noko_runner::dispatch::BackendEventReceipt for BindFixture {
    fn persist<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'a, ()> {
        unreachable!()
    }
}
impl noko_runner::runner::dispatch::MonitoredOutput for BindFixture {
    fn validate_and_stage(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        _: Value,
    ) -> Result<noko_runner::runner::execution::StagedStepOutput, String> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        _: &noko_session::SessionSnapshot,
        _: &noko_session::StepExecution,
    ) -> Result<Option<noko_workflow::model::StepId>, String> {
        unreachable!()
    }
}
impl ExecutionFactory for BindFixture {
    fn resolve(
        &self,
        _: &str,
        _: Option<&str>,
    ) -> Result<noko_graphql::execution::TrustedWorkflow, ExecutionRejection> {
        unreachable!()
    }
    fn driver(
        &self,
        _: &ValidatedWorkflow,
        _: &noko_workflow::validate::NodePayloads,
    ) -> Result<noko_runner::dispatch::driver::DispatchDriver, ExecutionRejection> {
        unreachable!()
    }
    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        payloads: &noko_workflow::validate::NodePayloads,
    ) -> Result<noko_runner::runner::dispatch::MonitoredDriver, ExecutionRejection> {
        use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind};
        let id = noko_workflow::model::NodeId::new("apple").unwrap();
        Ok(MonitoredDriver {
            nodes: [(
                id.clone(),
                MonitoredConfig {
                    kind: MonitoredKind::Stdio {
                        executor: Arc::new(BindFixture),
                        policies: Default::default(),
                        policy_input: Default::default(),
                    },
                    payload: noko_session::NodePayload {
                        input: payloads[&id].clone(),
                        tool_policy: noko_session::ToolPolicy {
                            preset: noko_session::ToolPolicyPreset::Default,
                        },
                    },
                    stall: noko_workflow::model::policy::resolve_stall_recovery(
                        None, None, None, None,
                    ),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                },
            )]
            .into(),
            clock: Arc::new(noko_clock::SystemClock),
            receipt: Arc::new(BindFixture),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(BindFixture),
        })
    }
}

#[tokio::test]
async fn apple_container_server_grant_binds_then_rejects_before_spawn() {
    use noko_graphql::execution::NativeHost;
    use noko_sandbox::{
        ContainerInventory, ContainerLimits, ContainerRuntime, DefaultContainerOverrides,
        HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    };
    use std::os::unix::fs::PermissionsExt;

    let temp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["app", "owner", "state", "work"] {
        let path = root.join(name);
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let registry = root.join("app/containers.toml");
    std::fs::write(&registry, "[profiles.apple]\nruntime='apple-container'\nimage='fixture:apple'\nrunnerPath='/fixture/apple'\n").unwrap();
    std::fs::set_permissions(registry, std::fs::Permissions::from_mode(0o600)).unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            "/fixture/apple".into(),
            ["fixture:apple".into()],
        )
        .unwrap();
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: root.join("work"),
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: Default::default(),
    };
    let paths = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let runner = Arc::new(Synthetic {
        started: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
        invocations: std::sync::atomic::AtomicUsize::new(0),
    });
    let config = noko_adapter::NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/cat")),
        policy,
        host: paths,
        container: None,
        container_limits: ContainerLimits::default(),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &root.join("pool"),
                1,
                Duration::from_secs(2),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        timeout: Duration::from_secs(2),
        runner: runner.clone(),
        redactor: noko_redact::Redactor::new(),
        progress_event: Arc::new(|| noko_runner::dispatch::ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: Value::Null,
            observed_at: std::time::SystemTime::now().into(),
        }),
        lifecycle: Arc::new(noko_adapter::NativeLifecycle::default()),
    };
    let id = noko_workflow::model::NodeId::new("apple").unwrap();
    let host = ServerNativeHost::from_host_config(
        [(id.clone(), config)].into(),
        inventory,
        DefaultContainerOverrides::default(),
    );
    let inputs = host.inputs(&id).unwrap();
    let payload =
        json!({"nodeType":"container","container":{"profile":"apple","command":["/bin/cat"]}});
    let rejection = match noko_adapter::bind_native_node(
        &payload,
        inputs.config,
        &inputs.default_container,
        &inputs.inventory,
    ) {
        Ok(_) => panic!("Apple Container bind must fail"),
        Err(rejection) => rejection,
    };
    assert_eq!(
        rejection,
        noko_adapter::NativeBindError::AppleContainerUnsupported
    );
    let workflow = ValidatedWorkflow {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({
                "id": "flow", "nodes": [{"id": "apple", "kind": "container"}]
            }))
            .unwrap(),
        )
        .unwrap(),
        steps: vec![],
        dynamic_child_step_budget: None,
    };
    let payloads = [(id, payload)].into();
    let factory = NativeDispatchFactory::new(Arc::new(BindFixture), Arc::new(host));
    let rejection = match factory.monitored_driver(&workflow, &payloads) {
        Ok(_) => panic!("server bind must reject Apple Container"),
        Err(rejection) => rejection,
    };
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(rejection.message, "Apple Container is not admitted");
    assert_eq!(
        runner.invocations.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
}
