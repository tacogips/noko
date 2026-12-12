#![forbid(unsafe_code)]

//! Opt-in privileged acceptance contract: run only in a disposable Linux mount and
//! network namespace as root, with an empty private source and protected stage and
//! journal directories. The engine must be local, isolated and preloaded; no pulls.
//! Required: NOKO_D22_REAL_ENGINE=1, NOKO_D22_SOURCE, NOKO_D22_STAGE,
//! NOKO_D22_JOURNAL, NOKO_D22_PRINCIPAL_UID/GID (nonzero),
//! NOKO_D22_ENGINE_RUNTIME (docker or podman), NOKO_D22_ENGINE_SOCKET,
//! NOKO_D22_ENGINE_SOCKET_UID, NOKO_D22_ENGINE_PEER_UID and pinned SHA-256
//! NOKO_D22_IMAGE_A/B. Both images must contain /fixture, emitting respectively
//! the JSONL records `{"image":"d22-image-a"}` and `{"image":"d22-image-b"}`; setpriv and python3 must be installed.
//! The broker framing fix and native execution are verified by the coordinator.
#[path = "native/interruption.rs"]
mod interruption;

use super::*;
use noko_sandbox::{
    ContainerRegistry, WorkflowContainer,
    mount_broker::{
        Custody, DirectorySlot, EngineGeneration, HostEngineConfig, HostNativeGrant, Rights,
        receive,
    },
    mount_stage::MountStageRoot,
    validate_sandbox_policy,
};
use rustix::{
    fs::{CWD, Mode, OFlags, ResolveFlags, openat2},
    net::{
        AddressFamily, SocketAddrUnix, SocketFlags, SocketType, accept, bind, listen, socket_with,
        sockopt::socket_peercred,
    },
};
use std::{
    fs,
    io::Write,
    os::{
        fd::OwnedFd,
        unix::net::{UnixListener, UnixStream},
    },
    path::Path,
    process::{Child, Command, Stdio},
    time::Instant,
};

struct ListenerGuard {
    done: Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl Drop for ListenerGuard {
    fn drop(&mut self) {
        self.done.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct OwnedChild(Child);
impl Drop for OwnedChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
const PRINCIPAL: &str = r#"
import array, os, socket, sys
source, packet_path, principal_path = sys.argv[1:]
p = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
p.connect(principal_path)
s = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
s.connect(packet_path)
fd = os.open(source, os.O_PATH | os.O_DIRECTORY | os.O_CLOEXEC)
s.sendmsg([b'NB\x01\x01\x07\x01'], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array('i', [fd]))])
p.settimeout(180)
p.recv(1)
"#;

fn staged(
    source: &Path,
    stage: &Path,
    custody: &mut Custody,
    uid: u32,
    gid: u32,
) -> (
    noko_sandbox::mount_broker::HostStageProvision,
    UnixStream,
    OwnedChild,
    Vec<String>,
) {
    let sockets = tempfile::tempdir_in("/tmp").unwrap();
    fs::set_permissions(sockets.path(), fs::Permissions::from_mode(0o755)).unwrap();
    let packet_path = sockets.path().join("packet");
    let principal_path = sockets.path().join("principal");
    let principal_listener = UnixListener::bind(&principal_path).unwrap();
    principal_listener.set_nonblocking(true).unwrap();
    let packet_listener: OwnedFd = socket_with(
        AddressFamily::UNIX,
        SocketType::SEQPACKET,
        SocketFlags::CLOEXEC | SocketFlags::NONBLOCK,
        None,
    )
    .unwrap();
    bind(
        &packet_listener,
        &SocketAddrUnix::new(&packet_path).unwrap(),
    )
    .unwrap();
    listen(&packet_listener, 1).unwrap();
    for path in [&packet_path, &principal_path] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o777)).unwrap();
    }
    let source_fd = openat2(
        CWD,
        source,
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )
    .unwrap();
    let slots = [DirectorySlot::new(7, Rights::Writable, source_fd).unwrap()];
    let mut command = Command::new("/usr/bin/setpriv");
    command
        .arg("--clear-groups")
        .arg(format!("--reuid={uid}"))
        .arg(format!("--regid={gid}"))
        .args(["/usr/bin/python3", "-c", PRINCIPAL])
        .arg(source)
        .arg(&packet_path)
        .arg(&principal_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    let child = OwnedChild(command.spawn().unwrap());
    let deadline = Instant::now() + Duration::from_secs(15);
    let (principal, _) = loop {
        match principal_listener.accept() {
            Ok(value) => break value,
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(10))
            }
            Err(error) => panic!("principal connection failed: {error}"),
        }
    };
    let packet = loop {
        match accept(&packet_listener) {
            Ok(value) => break value,
            Err(rustix::io::Errno::AGAIN) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(10))
            }
            Err(error) => panic!("packet connection failed: {error}"),
        }
    };
    let packet_peer = socket_peercred(&packet).unwrap();
    let stream_peer = socket_peercred(&principal).unwrap();
    assert_eq!(packet_peer.uid.as_raw(), uid);
    assert_eq!(packet_peer.gid.as_raw(), gid);
    assert_eq!(packet_peer.pid.as_raw_pid(), child.0.id() as i32);
    assert_eq!(packet_peer.uid, stream_peer.uid);
    assert_eq!(packet_peer.gid, stream_peer.gid);
    assert_eq!(packet_peer.pid, stream_peer.pid);
    // The helper sends before blocking on the principal socket; receive is nonblocking.
    let request = loop {
        match receive(&packet, uid, &slots) {
            Ok(request) => break request,
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline =>
            {
                std::thread::sleep(Duration::from_millis(10))
            }
            Err(error) => panic!("principal admission failed: {error}"),
        }
    };
    let root = MountStageRoot::open(stage).unwrap();
    let lease = custody.reserve(request, &root).unwrap();
    let names: Vec<_> = lease.stage_names().map(str::to_owned).collect();
    let provision = lease
        .stage_owned()
        .unwrap_or_else(|_| panic!("protected staging failed"));
    provision.validate().unwrap();
    (provision, principal, child, names)
}

struct NativeProgressReceipt;

impl BackendEventReceipt for NativeProgressReceipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
#[ignore = "requires isolated privileged Linux and a preloaded local engine"]
async fn real_catalog_server_engine_selection() {
    real_catalog_server_engine_fixture(false).await;
}

#[tokio::test]
#[ignore = "requires isolated privileged Linux and a preloaded local engine"]
async fn real_catalog_server_engine_interruption() {
    real_catalog_server_engine_fixture(true).await;
}

async fn real_catalog_server_engine_fixture(interrupt: bool) {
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
    let get = |name: &str| std::env::var(name).expect(name);
    assert_eq!(get("NOKO_D22_REAL_ENGINE"), "1");
    let uid: u32 = get("NOKO_D22_PRINCIPAL_UID").parse().unwrap();
    let gid: u32 = get("NOKO_D22_PRINCIPAL_GID").parse().unwrap();
    assert_ne!(uid, 0);
    let source = PathBuf::from(get("NOKO_D22_SOURCE"));
    let stage = PathBuf::from(get("NOKO_D22_STAGE"));
    let journal = PathBuf::from(get("NOKO_D22_JOURNAL"));
    let mut custody = Custody::open(&journal, 2).unwrap();
    assert_eq!(fs::read_dir(&source).unwrap().count(), 0);
    for name in ["home", "tmp"] {
        let dir = source.join(name);
        fs::create_dir(&dir).unwrap();
        std::os::unix::fs::chown(&dir, Some(uid), Some(gid)).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let image_a = get("NOKO_D22_IMAGE_A");
    let image_b = get("NOKO_D22_IMAGE_B");
    let image_interrupt = interrupt.then(|| get("NOKO_D22_IMAGE_INTERRUPT"));
    assert_ne!(image_a, image_b);
    let (runtime, runtime_name, runner) = match get("NOKO_D22_ENGINE_RUNTIME").as_str() {
        "docker" => (ContainerRuntime::Docker, "docker", "/usr/bin/docker"),
        "podman" => (ContainerRuntime::Podman, "podman", "/usr/bin/podman"),
        other => panic!("unsupported engine {other}"),
    };
    let registry = root.join("app/containers.toml");
    let registry_text = |image: &str| {
        format!(
            "default='fixture'\n[profiles.fixture]\nruntime='{runtime_name}'\nimage='{image}'\nrunnerPath='{runner}'\n"
        )
    };
    fs::write(&registry, registry_text(&image_a)).unwrap();
    fs::set_permissions(&registry, fs::Permissions::from_mode(0o600)).unwrap();
    for (name, mut selection) in [
        ("default", json!({"runtime":"default"})),
        (
            "concrete",
            json!({"runtime":runtime_name,"image":image_a,"runnerPath":runner}),
        ),
        ("unavailable", json!({"runtime":"default"})),
    ] {
        let dir = root.join("workflows").join(name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({"id":name,"nodeRegistry":[{"id":if name == "unavailable" { "unavailable" } else { "native" },"nodeFile":"node.json"}],"steps":[{"id":"native","nodeId":if name == "unavailable" { "unavailable" } else { "native" }}]})).unwrap()).unwrap();
        selection["command"] = json!(["/fixture"]);
        fs::write(
            dir.join("node.json"),
            serde_json::to_vec(&json!({"nodeType":"container","container":selection})).unwrap(),
        )
        .unwrap();
    }
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let selectors = ["default", "concrete", "unavailable"]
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
    let mut config = native.inputs(&native_id).unwrap().config;
    config.command = Arc::new(|| CommandSpec::new("/fixture"));
    config.progress_event = Arc::new(|| noko_runner::dispatch::ObservedBackendEvent {
        kind: "output".into(),
        is_heartbeat: false,
        backend_session_id: None,
        streamed_text_delta: None,
        payload: Value::Null,
        observed_at: std::time::SystemTime::now().into(),
    });
    config.policy.working_dir = source.clone();
    config.host.state_dir = source.clone();
    config.timeout = Duration::from_secs(60);
    let policy = config.policy.clone();
    let host_paths = config.host.clone();
    let limits = config.container_limits;
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            runtime,
            PathBuf::from(runner),
            [image_a.clone(), image_b.clone()],
        )
        .unwrap();
    if let Some(image) = &image_interrupt {
        inventory
            .register(
                runtime,
                PathBuf::from(runner),
                [image_a.clone(), image_b.clone(), image.clone()],
            )
            .unwrap();
    }
    let generation = noko_sandbox::mount_broker::EngineGeneration::new("service-fixture").unwrap();
    let mut engine = noko_sandbox::mount_broker::HostEngineConfig::new(
        PathBuf::from(get("NOKO_D22_ENGINE_SOCKET")),
        get("NOKO_D22_ENGINE_SOCKET_UID").parse().unwrap(),
        get("NOKO_D22_ENGINE_PEER_UID").parse().unwrap(),
        generation.clone(),
    )
    .unwrap();
    if runtime == ContainerRuntime::Podman {
        use noko_sandbox::mount_broker::{PodmanEngineIdentity, PodmanStorageAuthority};
        let storage = PodmanStorageAuthority::open(
            PathBuf::from(get("NOKO_D22_PODMAN_GRAPH_ROOT")),
            PathBuf::from(get("NOKO_D22_PODMAN_RUN_ROOT")),
            "vfs".into(),
            PodmanEngineIdentity {
                version: "5.4.2".into(),
                api_version: "5.4.2".into(),
                runtime_name: "runc".into(),
                runtime_path: "/usr/bin/runc".into(),
                runtime_version: "1.1.15+ds1".into(),
                oci_spec_version: "1.2.0".into(),
                cgroup_manager: "cgroupfs".into(),
            },
            generation,
        )
        .unwrap();
        engine = engine.with_podman_storage(storage).unwrap();
    }
    let engine = std::sync::Arc::new(engine);
    let broker = noko_server::builtin_execution::LinuxNodeBroker::new(
        engine.clone(),
        runtime,
        runner.into(),
    )
    .unwrap();
    let second_broker = noko_server::builtin_execution::LinuxNodeBroker::new(
        engine.clone(),
        runtime,
        runner.into(),
    )
    .unwrap();
    let unavailable_id = NodeId::new("unavailable").unwrap();
    let unavailable_config = noko_server::builtin_execution::ServerNativeHost::from_host_config(
        [(unavailable_id.clone(), config)].into(),
        inventory.clone(),
        DefaultContainerOverrides::default(),
    );
    let config = unavailable_config.inputs(&unavailable_id).unwrap().config;
    let second_config = unavailable_config.inputs(&unavailable_id).unwrap().config;
    let unavailable_config = unavailable_config.inputs(&unavailable_id).unwrap().config;
    // A protected endpoint that accepts and immediately closes is unavailable,
    // while its accept count proves that engine qualification reached the socket.
    let unavailable_dir = tempfile::tempdir_in(stage.parent().unwrap()).unwrap();
    let unavailable_socket = unavailable_dir.path().join("unavailable.sock");
    let listener = UnixListener::bind(&unavailable_socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let listener_thread = std::thread::spawn({
        let accepts = accepts.clone();
        let done = done.clone();
        move || {
            while !done.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        accepts.fetch_add(1, Ordering::SeqCst);
                        drop(stream);
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5))
                    }
                    Err(error) => panic!("unavailable listener: {error}"),
                }
            }
        }
    });
    let mut listener_guard = ListenerGuard {
        done,
        thread: Some(listener_thread),
    };
    let unavailable_engine = Arc::new(
        HostEngineConfig::new(
            unavailable_socket,
            0,
            0,
            EngineGeneration::new("unavailable").unwrap(),
        )
        .unwrap(),
    );
    let unavailable_broker = noko_server::builtin_execution::LinuxNodeBroker::new(
        unavailable_engine,
        runtime,
        runner.into(),
    )
    .unwrap();
    let route_mode = Arc::new(AtomicUsize::new(0));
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
                move |_, payloads| {
                    let id = if payloads.contains_key(&NodeId::new("unavailable").unwrap()) {
                        NodeId::new("unavailable").unwrap()
                    } else {
                        NodeId::new("native").unwrap()
                    };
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
                        receipt: Arc::new(NativeProgressReceipt),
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
            linux_brokers: [
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("default").unwrap(),
                        node: native_id.clone(),
                    },
                    broker.clone(),
                ),
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("concrete").unwrap(),
                        node: native_id.clone(),
                    },
                    second_broker,
                ),
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("unavailable").unwrap(),
                        node: unavailable_id.clone(),
                    },
                    unavailable_broker,
                ),
            ]
            .into(),
            nodes: [
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("default").unwrap(),
                        node: native_id.clone(),
                    },
                    config,
                ),
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("concrete").unwrap(),
                        node: native_id,
                    },
                    second_config,
                ),
                (
                    noko_server::builtin_execution::NativeNodeKey {
                        workflow: WorkflowId::new("unavailable").unwrap(),
                        node: unavailable_id,
                    },
                    unavailable_config,
                ),
            ]
            .into(),
            inventory: inventory.clone(),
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
    for (name, image, expected) in [
        ("default", &image_a, "d22-image-a"),
        ("default", &image_b, "d22-image-b"),
        ("concrete", &image_a, "d22-image-a"),
    ] {
        fs::write(
            &registry,
            registry_text(if name == "concrete" { &image_b } else { image }),
        )
        .unwrap();
        let spec: noko_workflow::instance::sandbox::Sandbox =
            serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
        let selected = ContainerRegistry::parse_toml(&registry_text(image))
            .unwrap()
            .resolve_workflow_sandbox(&spec, &DefaultContainerOverrides::default(), &inventory)
            .unwrap()
            .unwrap();
        let target = match selected {
            WorkflowContainer::Resolved(target) => target,
            _ => panic!("unresolved target"),
        };
        let (provision, mut principal, mut child, names) =
            staged(&source, &stage, &mut custody, uid, gid);
        let mut command = CommandSpec::new("/fixture");
        command.inherit_env = false;
        command.stdin = Some(Vec::new());
        let admitted = validate_sandbox_policy(&policy, &host_paths).unwrap();
        let grant = HostNativeGrant::new(
            provision,
            target.clone(),
            engine.clone(),
            &command,
            &admitted,
            limits,
        )
        .unwrap_or_else(|failure| panic!("grant binding failed: {}", failure.error));
        broker
            .provision(target, grant, principal.try_clone().unwrap())
            .unwrap();
        let query = format!(
            "mutation {{ executeWorkflow(input: {{workflowName: \"{name}\", maxSteps: 1}}) {{ sessionId status }} }}"
        );
        let (_, response) = post(address, "Authorization: Bearer operate\r\n", &query).await;
        assert!(response.get("errors").is_none(), "{response}");
        assert_eq!(
            response["data"]["executeWorkflow"]["status"], "completed",
            "{response}"
        );
        let id = SessionId::new(
            response["data"]["executeWorkflow"]["sessionId"]
                .as_str()
                .unwrap(),
        )
        .unwrap();
        let (_, snapshot) = store.load_owned_snapshot(&id, "fixture").unwrap().unwrap();
        let output = snapshot.executions[0].accepted_output.as_ref().unwrap();
        assert_eq!(output, &json!({"image": expected}));
        assert!(
            names.iter().all(|name| !stage.join(name).exists()),
            "stage not retired"
        );
        principal.write_all(b"x").unwrap();
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            if let Some(status) = child.0.try_wait().unwrap() {
                assert!(status.success());
                break;
            }
            assert!(Instant::now() < deadline, "principal did not exit");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    if let Some(image) = &image_interrupt {
        interruption::run(
            address,
            &control,
            &store,
            &native,
            &source,
            &stage,
            &mut custody,
            uid,
            gid,
            image,
            &journal,
            &registry,
            &registry_text,
            &inventory,
            &policy,
            &host_paths,
            limits,
            &engine,
            &broker,
            runtime,
            runner,
        )
        .await;
    }
    fs::write(&registry, "[profiles]\n").unwrap();
    let (_, response) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"default\", maxSteps: 1}) { sessionId status } }").await;
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "INVALID_EXECUTION",
        "{response}"
    );
    fs::write(&registry, registry_text(&image_a)).unwrap();
    let (_, unavailable) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"unavailable\", maxSteps: 1}) { sessionId status } }").await;
    assert_eq!(
        unavailable["errors"][0]["extensions"]["code"], "EXECUTION_FAILED",
        "{unavailable}"
    );
    let deadline = Instant::now() + Duration::from_secs(1);
    while accepts.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    listener_guard.done.store(true, Ordering::SeqCst);
    listener_guard.thread.take().unwrap().join().unwrap();
    assert!(
        accepts.load(Ordering::SeqCst) > 0,
        "engine socket was not reached"
    );
    assert_eq!(native.fallback.load(Ordering::SeqCst), 0);
    assert_eq!(native.processes.load(Ordering::SeqCst), 0);
    stop.cancel();
    server.await.unwrap().unwrap();
}
