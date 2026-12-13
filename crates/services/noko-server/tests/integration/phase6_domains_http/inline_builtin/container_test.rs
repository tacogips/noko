#![forbid(unsafe_code)]

#[cfg(target_os = "linux")]
#[path = "container_test/native.rs"]
mod native;

use super::*;
use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_redact::Redactor;
use noko_runner::dispatch::MonitoredStdioExecutor;
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy,
};
use std::{path::PathBuf, sync::atomic::Ordering};

#[derive(Default)]
struct NativeFixture {
    root: PathBuf,
    admissions: Arc<AtomicUsize>,
    processes: Arc<AtomicUsize>,
    fallback: Arc<AtomicUsize>,
}
impl NativeHost for NativeFixture {
    fn allow_legacy_unqualified_inputs(&self) -> bool {
        true
    }
    fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                PathBuf::from("/opt/fixture/container"),
                ["fixture:local".into(), "fixture:concrete".into()],
            )
            .unwrap();
        let admissions = self.admissions.clone();
        // The process runner is synthetic and rejects every invocation.
        let runner = Arc::new(NativeFixture {
            root: self.root.clone(),
            admissions: self.admissions.clone(),
            processes: self.processes.clone(),
            fallback: self.fallback.clone(),
        });
        Ok(NativeInputs {
            default_container: DefaultContainerOverrides::default(),
            inventory,
            config: NativeHostConfig {
                command: Arc::new(move || {
                    admissions.fetch_add(1, Ordering::SeqCst);
                    CommandSpec::new("/bin/cat")
                }),
                policy: SandboxPolicy {
                    backend: SandboxBackend::Container,
                    ipc: SandboxIpcProfile::GeneralCommand,
                    network: NetworkPolicy::Denied,
                    working_dir: self.root.join("work"),
                    read_paths: vec![],
                    write_paths: vec![],
                    deny_write_paths: Vec::new(),
                    credential_paths: vec![],
                    environment: Default::default(),
                },
                host: HostPaths {
                    app_root: self.root.join("app"),
                    owner_home: self.root.join("home"),
                    state_dir: self.root.join("state"),
                },
                container: None,
                container_limits: ContainerLimits::default(),
                pool: Arc::new(
                    AdmissionPool::new(
                        &self.root.join("pool"),
                        1,
                        Duration::from_secs(1),
                        Duration::ZERO,
                    )
                    .unwrap(),
                ),
                weight: 1,
                timeout: Duration::from_secs(2),
                runner,
                redactor: Redactor::new(),
                progress_event: Arc::new(|| unreachable!()),
                lifecycle: Arc::new(NativeLifecycle::default()),
            },
        })
    }
}
impl ProcessRunner for NativeFixture {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.processes.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(ProcrunError::InvalidCommand("unexpected process".into())) })
    }
}
impl MonitoredStdioExecutor for NativeFixture {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}

#[tokio::test]
async fn authored_registry_container_launch_rejects_unadmitted_apple_default_and_concrete() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    for dir in [
        "app",
        "home",
        "state",
        "work",
        "temporary",
        "temporary-workflows/.registry-state/locks",
        "temporary-workflows/.registry-state/transactions",
    ] {
        std::fs::create_dir_all(root.join(dir)).unwrap();
        std::fs::set_permissions(root.join(dir), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let registry = root.join("app/containers.toml");
    std::fs::write(&registry, "default='fixture'\n[profiles.fixture]\nruntime='apple-container'\nimage='fixture:local'\nrunnerPath='/opt/fixture/container'\n").unwrap();
    std::fs::set_permissions(&registry, std::fs::Permissions::from_mode(0o600)).unwrap();
    for (name, selection) in [
        ("default", json!({"runtime":"default"})),
        (
            "concrete",
            json!({"runtime":"apple-container", "image":"fixture:concrete", "runnerPath":"/opt/fixture/container"}),
        ),
        (
            "route-mismatch",
            json!({"runtime":"docker", "image":"fixture:concrete", "runnerPath":"/usr/bin/docker"}),
        ),
    ] {
        let dir = root.join("workflows").join(name);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({"id":name,"nodeRegistry":[{"id":"native","nodeFile":"node.json"}],"steps":[{"id":"native","nodeId":"native"}]})).unwrap()).unwrap();
        let mut container = selection;
        container["command"] = json!(["/bin/cat"]);
        std::fs::write(
            dir.join("node.json"),
            serde_json::to_vec(&json!({"nodeType":"container", "container":container})).unwrap(),
        )
        .unwrap();
    }
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let selectors = ["default", "concrete", "route-mismatch"]
        .into_iter()
        .map(|name| {
            let origin = catalog
                .resolve(&noko_registry::catalog::WorkflowQuery {
                    scope: noko_registry::catalog::WorkflowScope::User,
                    name: name.into(),
                    origin_id: None,
                    include_deactivated: false,
                })
                .unwrap()
                .candidate
                .origin_id;
            (name.to_owned(), (origin, WorkflowId::new(name).unwrap()))
        })
        .collect();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let native = Arc::new(NativeFixture {
        root: root.clone(),
        ..Default::default()
    });
    let native_id = NodeId::new("native").unwrap();
    let trusted = native.inputs(&native_id).unwrap();
    let pool = trusted.config.pool.clone();
    let server_native = noko_server::builtin_execution::ServerNativeHost::from_host_config(
        [(native_id.clone(), trusted.config)].into_iter().collect(),
        trusted.inventory,
        trusted.default_container,
    );
    let first = server_native.inputs(&native_id).unwrap();
    let second = server_native.inputs(&native_id).unwrap();
    assert!(!Arc::ptr_eq(
        &first.config.lifecycle,
        &second.config.lifecycle
    ));
    assert!(Arc::ptr_eq(&first.config.pool, &pool));
    assert!(Arc::ptr_eq(&second.config.pool, &pool));
    assert!(
        server_native
            .inputs(&NodeId::new("unknown").unwrap())
            .is_err()
    );
    #[cfg(target_os = "linux")]
    {
        use noko_sandbox::mount_broker::{EngineGeneration, HostEngineConfig};
        use noko_server::builtin_execution::LinuxNodeBroker;
        let engine = Arc::new(
            HostEngineConfig::new(
                root.join("engine.sock"),
                0,
                0,
                EngineGeneration::new("test").unwrap(),
            )
            .unwrap(),
        );
        let broker =
            LinuxNodeBroker::new(engine, ContainerRuntime::Docker, "/usr/bin/docker".into())
                .unwrap();
        let other = NodeId::new("other").unwrap();
        let make_host = || {
            let first = native.inputs(&native_id).unwrap();
            let second = native.inputs(&other).unwrap();
            noko_server::builtin_execution::ServerNativeHost::from_host_config(
                [
                    (native_id.clone(), first.config),
                    (other.clone(), second.config),
                ]
                .into(),
                first.inventory,
                first.default_container,
            )
        };
        assert!(
            make_host()
                .with_linux_brokers(
                    [
                        (native_id.clone(), broker.clone()),
                        (other.clone(), broker.clone()),
                    ]
                    .into()
                )
                .is_err()
        );
        assert!(
            make_host()
                .with_linux_brokers([(NodeId::new("unknown").unwrap(), broker.clone()),].into())
                .is_err()
        );
        let scoped = make_host()
            .with_linux_brokers([(native_id.clone(), broker)].into())
            .unwrap();
        assert!(scoped.linux_broker(&native_id).unwrap().is_some());
        assert!(scoped.linux_broker(&other).unwrap().is_none());
        assert!(
            scoped
                .linux_broker(&NodeId::new("unknown").unwrap())
                .is_err()
        );
    }
    let route_mode = Arc::new(AtomicUsize::new(0));
    let mismatch_checks = Arc::new(AtomicUsize::new(0));
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors,
        plugins: PluginCatalog::default(),
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: Some(Arc::new({
                let clock = clock.clone();
                let native = native.clone();
                let route_mode = route_mode.clone();
                let mismatch_checks = mismatch_checks.clone();
                move |_, payloads| {
                    let id = NodeId::new("native").unwrap();
                    let mode = route_mode.load(Ordering::SeqCst);
                    if mode != 0 {
                        mismatch_checks.fetch_add(1, Ordering::SeqCst);
                    }
                    let input = if mode == 2 {
                        json!({"nodeType":"container", "container":{"runtime":"other"}})
                    } else {
                        payloads[&id].clone()
                    };
                    Ok(MonitoredDriver {
                        nodes: [(
                            id.clone(),
                            MonitoredConfig {
                                kind: MonitoredKind::Stdio {
                                    executor: native.clone(),
                                    policies: Default::default(),
                                    policy_input: Default::default(),
                                },
                                payload: NodePayload {
                                    input,
                                    tool_policy: ToolPolicy {
                                        preset: ToolPolicyPreset::Default,
                                    },
                                },
                                stall: resolve_stall_recovery(None, None, None, None),
                                deadline: None,
                                teardown_timeout: Duration::from_secs(1),
                            },
                        )]
                        .into_iter()
                        .filter(|_| mode != 1)
                        .collect(),
                        clock: clock.clone(),
                        receipt: Arc::new(Receipt),
                        observer: None,
                        follow_up: None,
                        workspace_probe: None,
                        output: Arc::new(Ports),
                    })
                }
            })),
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let domains = Arc::new(full_profiles::Domains::default());
    let providers = GraphqlProviderBundle {
        registry: Arc::new(Registry::default()),
        plugins: Arc::new(GraphPlugin::default()),
        routines: Arc::new(RoutineProvider::new(
            store.clone(),
            root.join("events"),
            root.to_str().unwrap().to_owned(),
            None,
            None,
        )),
        definition: Arc::new(DefinitionProvider::new(
            store.clone(),
            Arc::new(Authority(Mutex::new(vec![]))),
        )),
        handover: Arc::new(Provider::default()),
        execution: Arc::new(noko_graphql::execution::SqliteExecutionProvider::new(
            store.clone(),
            factory.clone(),
            clock.clone(),
        )),
        console: Arc::new(Console),
        configuration: Arc::new(Config),
        providers: domains,
    };
    let builtins = BuiltinPorts {
        root: root.clone(),
        grants: BTreeMap::new(),
        command: None,
        data_config: Arc::new(Ports),
        store: store.clone(),
        clock,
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
        launch: Arc::new({
            let root = root.clone();
            move || PluginLaunchHost {
                app_root: root.clone(),
                owner_home: root.clone(),
                worker_executable: root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            }
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Ports),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(1),
    };
    let ports = noko_server::builtin_execution::CatalogServerPorts {
        profile: HostSurfaceProfile::ServeBrowser,
        providers,
        factory,
        native: noko_server::builtin_execution::NativeServerConfig {
            #[cfg(target_os = "linux")]
            linux_brokers: BTreeMap::new(),
            nodes: ["default", "concrete", "route-mismatch"]
                .into_iter()
                .map(|workflow| {
                    (
                        noko_server::builtin_execution::NativeNodeKey {
                            workflow: WorkflowId::new(workflow).unwrap(),
                            node: native_id.clone(),
                        },
                        native.inputs(&native_id).unwrap().config,
                    )
                })
                .collect(),
            inventory: native
                .inputs(&NodeId::new("native").unwrap())
                .unwrap()
                .inventory,
            default_container: DefaultContainerOverrides::default(),
        },
        builtins,
        restricted_machine: false,
        admission: ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        principals: Arc::new(Sources),
        identity: ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let (launcher, ingress) = noko_server::work_execution::work_channel(
        store.clone(),
        std::num::NonZeroUsize::new(1).unwrap(),
    );
    let host = Arc::new(
        noko_graphql::handover::RuntimeHandoverHost::new(
            vec![],
            std::num::NonZeroUsize::new(1).unwrap(),
            std::num::NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    let server = tokio::spawn(noko_server::builtin_execution::serve_catalog_with_work(
        listener,
        ports,
        ConnectionLimits::default(),
        stop.clone(),
        ingress,
        host,
    ));
    for name in ["default", "concrete"] {
        let query = format!(
            "mutation {{ executeWorkflow(input: {{workflowName: \"{name}\", maxSteps: 1}}) {{ sessionId status }} }}"
        );
        let (_, response) = post(address, "Authorization: Bearer operate\r\n", &query).await;
        assert_eq!(
            response["errors"][0]["extensions"]["code"], "INVALID_EXECUTION",
            "{response}"
        );
        assert_eq!(
            response["errors"][0]["message"], "Apple Container is not admitted",
            "{response}"
        );
    }
    for mode in [1, 2] {
        route_mode.store(mode, Ordering::SeqCst);
        let (_, response) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"route-mismatch\", maxSteps: 1}) { sessionId status } }").await;
        assert_eq!(
            response["errors"][0]["extensions"]["code"], "INVALID_EXECUTION",
            "{response}"
        );
        assert_eq!(
            response["errors"][0]["message"], "Trusted built-in configuration unavailable",
            "{response}"
        );
        assert_eq!(mismatch_checks.load(Ordering::SeqCst), mode);
    }
    assert_eq!(native.fallback.load(Ordering::SeqCst), 0);
    assert_eq!(native.admissions.load(Ordering::SeqCst), 0);
    assert_eq!(native.processes.load(Ordering::SeqCst), 0);
    stop.cancel();
    server.await.unwrap().unwrap();
    drop(launcher);
}
