#![forbid(unsafe_code)]

use super::*;
use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_graphql::execution::{ExecutionPrincipal, ExecutionProvider, StopSessionInput};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_redact::Redactor;
use noko_runner::dispatch::MonitoredStdioExecutor;
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy,
};
use noko_sqlitex::turso::params;
use std::{path::PathBuf, sync::atomic::Ordering};

#[derive(Default)]
struct NativeFixture {
    root: PathBuf,
    admissions: Arc<AtomicUsize>,
    processes: Arc<AtomicUsize>,
    fallback: Arc<AtomicUsize>,
    started: Arc<tokio::sync::Notify>,
    stopped: Arc<AtomicUsize>,
    unverified: bool,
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
            started: self.started.clone(),
            stopped: self.stopped.clone(),
            unverified: self.unverified,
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
                    backend: SandboxBackend::Seatbelt,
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
                timeout: Duration::from_secs(30),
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
        Box::pin(async { unreachable!() })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        _: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            self.processes.fetch_add(1, Ordering::SeqCst);
            self.started.notify_one();
            cancel.cancelled().await;
            self.stopped.fetch_add(1, Ordering::SeqCst);
            ProcessReport {
                result: Err(ProcrunError::Cancelled),
                shutdown: if self.unverified {
                    ShutdownProof::Unverified
                } else {
                    ShutdownProof::ConfirmedStopped
                },
                owner: None,
            }
        })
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
async fn running_native_command_local_stop_releases_admission() {
    cancellation_fixture(false).await;
}

#[test]
fn unverified_native_stop_retains_custody_in_isolated_process() {
    const CHILD: &str = "NOKO_D22_UNVERIFIED_CHILD";
    if std::env::var_os(CHILD).is_some() {
        tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(cancellation_fixture(true));
        return;
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "inline_builtin::cancellation_test::unverified_native_stop_retains_custody_in_isolated_process", "--nocapture"])
        .env(CHILD, "1")
        .output().unwrap();
    assert!(
        output.status.success(),
        "isolated fixture failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "isolated fixture did not run: {}",
        String::from_utf8_lossy(&output.stdout)
    );
}

async fn cancellation_fixture(unverified: bool) {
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
    let dir = root.join("workflows/default");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"default","nodeRegistry":[{"id":"native","nodeFile":"node.json"}],"steps":[{"id":"native","nodeId":"native"}]})).unwrap()).unwrap();
    std::fs::write(dir.join("fixture-executable"), b"synthetic fixture").unwrap();
    std::fs::set_permissions(
        dir.join("fixture-executable"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::write(dir.join("node.json"), serde_json::to_vec(&json!({"nodeType":"command","command":{"executable":"fixture-executable"},"sandbox":{"backend":"seatbelt"}})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let selectors = ["default"]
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
        unverified,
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
    // Ordinary non-container native commands are supplied through the host's
    // monitored driver; the catalog composition retains that driver.
    let lifecycle = first.config.lifecycle.clone();
    let native_adapter = Arc::new(noko_adapter::NativeAdapter::new(first.config));
    let command_payload = json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"seatbelt"}});
    let monitored = MonitoredDriver {
        nodes: [(
            native_id.clone(),
            MonitoredConfig {
                kind: MonitoredKind::Stdio {
                    executor: native_adapter,
                    policies: Default::default(),
                    policy_input: Default::default(),
                },
                payload: NodePayload {
                    input: command_payload,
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
        .collect(),
        clock: clock.clone(),
        receipt: Arc::new(Receipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Ports),
    };
    let route_mode = Arc::new(AtomicUsize::new(0));
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors,
        plugins: PluginCatalog::default(),
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(monitored),
            monitored_factory: Some(Arc::new({
                let clock = clock.clone();
                let native = native.clone();
                let route_mode = route_mode.clone();
                move |_, payloads| {
                    let id = NodeId::new("native").unwrap();
                    let mode = route_mode.load(Ordering::SeqCst);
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
            nodes: [(
                noko_server::builtin_execution::NativeNodeKey {
                    workflow: WorkflowId::new("default").unwrap(),
                    node: native_id,
                },
                second.config,
            )]
            .into_iter()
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
    let (app, control) = HttpApplication::with_catalog_execution_control(ports).unwrap();
    let server = tokio::spawn(serve(
        listener,
        Arc::new(app),
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let mut launch = tokio::spawn(async move {
        post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"default\", maxSteps: 1}) { sessionId status } }").await
    });
    tokio::select! { result = &mut launch => panic!("launch completed before start: {result:?}"), result = tokio::time::timeout(Duration::from_secs(10), native.started.notified()) => result.expect("native backend must start"), }
    assert!(
        pool.acquire(
            1,
            tokio::time::Instant::now() + Duration::from_millis(50),
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    let session: String = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT session_id FROM workflow_execution_owners WHERE owner = 'fixture'",
                    [],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    let query = format!(
        "mutation {{ stopSession(input: {{workflowId: \"default\", sessionId: \"{session}\"}}) {{ status }} }}"
    );
    let (_, rejected) = post(address, "Authorization: Bearer operate\r\n", &query).await;
    assert_eq!(
        rejected["errors"][0]["extensions"]["code"], "scope_insufficient",
        "{rejected}"
    );
    assert_eq!(native.stopped.load(Ordering::SeqCst), 0);
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        control.stop_session(
            &ExecutionPrincipal::for_test("fixture", Scope::Operate, true),
            StopSessionInput {
                workflow_id: "default".into(),
                session_id: session.clone(),
                reason: None,
                manager_session_id: None,
            },
        ),
    )
    .await
    .unwrap();
    let (_, response) = launch.await.unwrap();
    assert_eq!(native.stopped.load(Ordering::SeqCst), 1);
    assert_eq!(native.processes.load(Ordering::SeqCst), 1);
    if unverified {
        assert!(result.is_err(), "unverified shutdown must not settle");
        assert!(response.get("errors").is_some(), "{response}");
        assert!(lifecycle.is_fenced());
        assert!(
            pool.acquire(
                1,
                tokio::time::Instant::now() + Duration::from_millis(50),
                &CancellationToken::new()
            )
            .await
            .is_err()
        );
        let (_, conflict) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"default\", maxSteps: 1}) { sessionId status } }").await;
        assert!(conflict.get("errors").is_some(), "{conflict}");
        assert_eq!(native.processes.load(Ordering::SeqCst), 1);
        let owner_count: i64 = store.transaction(|tx| Ok(tx.connection().query_row("SELECT COUNT(*) FROM workflow_execution_owners WHERE session_id = ?1 AND owner = 'fixture'", params![&session], |row| row.get(0)).unwrap())).unwrap();
        assert_eq!(owner_count, 1);
        let unsettled: i64 = store.transaction(|tx| Ok(tx.connection().query_row("SELECT COUNT(*) FROM workflow_attempt_proofs WHERE session_id = ?1 AND owner = 'fixture' AND settled = 0", params![&session], |row| row.get(0)).unwrap())).unwrap();
        assert_eq!(unsettled, 1);
    } else {
        let result = result.unwrap();
        assert_eq!(result.status.as_deref(), Some("cancelled"));
        assert_eq!(result.session_id.as_deref(), Some(session.as_str()));
        assert_eq!(
            response["data"]["executeWorkflow"]["status"], "cancelled",
            "{response}"
        );
        assert!(!lifecycle.is_fenced());
        let lease = pool
            .acquire(
                1,
                tokio::time::Instant::now() + Duration::from_secs(1),
                &CancellationToken::new(),
            )
            .await
            .unwrap();
        drop(lease);
    }
    stop.cancel();
    server.await.unwrap().unwrap();
}
