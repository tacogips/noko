#![forbid(unsafe_code)]
#![cfg(target_os = "linux")]

//! Real-engine acceptance using the registered-principal staging fixture.
use noko_adapter::{LinuxBrokerExecution, LinuxBrokerPort, OwnedLinuxBrokerPort};
use noko_procrun::ShutdownProof;
use noko_sandbox::{
    ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy, WorkflowContainer,
    mount_broker::{
        Custody, DirectorySlot, EngineIoControl, FullContainerId, OutputPoll, Rights, receive,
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
        unix::{
            fs::PermissionsExt,
            net::{UnixListener, UnixStream},
        },
    },
    path::PathBuf,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

#[path = "d22_engine_acceptance/node_output.rs"]
mod node_output;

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

#[tokio::test]
#[ignore = "requires an isolated native Linux host, protected stage, registered principal and real local engine"]
async fn real_engine_acceptance() {
    real_engine_fixture(None, false).await;
}

#[tokio::test]
#[ignore = "requires the real-engine fixture and NOKO_D22_OUTPUT_SCENARIO"]
async fn real_engine_node_output() {
    real_engine_fixture(None, true).await;
}

#[tokio::test]
#[ignore = "requires the isolated Podman fixture with private mount and network namespaces"]
async fn real_podman_reopen_before_remove() {
    real_engine_fixture(Some(RecoveryPoint::Initialized), false).await;
}

#[tokio::test]
#[ignore = "requires the isolated Podman fixture with private mount and network namespaces"]
async fn real_podman_reopen_after_interrupted_init() {
    real_engine_fixture(Some(RecoveryPoint::InitWithoutWitness), false).await;
}

#[tokio::test]
#[ignore = "requires the isolated Podman fixture with private mount and network namespaces"]
async fn real_podman_reopen_after_exit() {
    real_engine_fixture(Some(RecoveryPoint::Exited), false).await;
}

enum RecoveryPoint {
    Initialized,
    InitWithoutWitness,
    Exited,
}

async fn real_engine_fixture(recovery: Option<RecoveryPoint>, node_output: bool) {
    let get = |name: &str| std::env::var(name).expect(name);
    let uid: u32 = get("NOKO_D22_PRINCIPAL_UID").parse().unwrap();
    let gid: u32 = get("NOKO_D22_PRINCIPAL_GID").parse().unwrap();
    assert_ne!(uid, 0);
    assert_eq!(get("NOKO_D22_REAL_ENGINE"), "1");
    let source = PathBuf::from(get("NOKO_D22_SOURCE"));
    assert_eq!(
        fs::read_dir(&source).unwrap().count(),
        0,
        "source must be empty"
    );
    for name in ["home", "tmp"] {
        let directory = source.join(name);
        fs::create_dir(&directory).unwrap();
        std::os::unix::fs::chown(&directory, Some(uid), Some(gid)).unwrap();
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(source.join("admitted"), b"synthetic-stage-content\n").unwrap();
    fs::set_permissions(source.join("admitted"), fs::Permissions::from_mode(0o644)).unwrap();
    let stage = PathBuf::from(get("NOKO_D22_STAGE"));
    let journal = PathBuf::from(get("NOKO_D22_JOURNAL"));
    let sentinel = tempfile::NamedTempFile::new_in(stage.parent().unwrap()).unwrap();
    assert!(!sentinel.path().starts_with(&source));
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
        &source,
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
        .arg(&source)
        .arg(&packet_path)
        .arg(&principal_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    let mut child = OwnedChild(command.spawn().unwrap());
    let deadline = Instant::now() + Duration::from_secs(15);
    let (mut principal, _) = loop {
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
    let root = MountStageRoot::open(&stage).unwrap();
    let mut custody = Custody::open(&journal, 2).unwrap();
    let lease = custody.reserve(request, &root).unwrap();
    let names: Vec<_> = lease.stage_names().map(str::to_owned).collect();
    let provision = lease
        .stage_owned()
        .unwrap_or_else(|_| panic!("protected staging failed"));
    provision.validate().unwrap();
    // The real staged descriptor must match the normal production mount policy.
    let host = HostPaths {
        app_root: stage.parent().unwrap().join("app"),
        owner_home: stage.parent().unwrap().join("owner"),
        state_dir: source.clone(),
    };
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: source.clone(),
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: Default::default(),
    };
    let admitted = validate_sandbox_policy(&policy, &host).unwrap();
    assert_eq!(
        provision.validate_policy(&admitted).unwrap(),
        vec![source.clone()]
    );
    let image = get("NOKO_D22_IMAGE");
    let (runtime, name, runner) = match get("NOKO_D22_ENGINE_RUNTIME").as_str() {
        "docker" => (ContainerRuntime::Docker, "docker", "/usr/bin/docker"),
        "podman" => (ContainerRuntime::Podman, "podman", "/usr/bin/podman"),
        value => panic!("unsupported fixture runtime: {value}"),
    };
    let mut inventory = ContainerInventory::default();
    inventory
        .register(runtime, PathBuf::from(runner), [image.clone()])
        .unwrap();
    let registry = ContainerRegistry::parse_toml(&format!(
        "default='fixture'\n[profiles.fixture]\nruntime='{name}'\nimage='{image}'\nrunnerPath='{runner}'\n"
    ))
    .unwrap();
    let spec: noko_workflow::instance::sandbox::Sandbox =
        serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
    let target = match registry
        .resolve_workflow_sandbox(&spec, &DefaultContainerOverrides::default(), &inventory)
        .unwrap()
        .unwrap()
    {
        WorkflowContainer::Resolved(target) => target,
        _ => panic!("expected registered target"),
    };
    let generation = noko_sandbox::mount_broker::EngineGeneration::new("fixture").unwrap();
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
    if node_output {
        assert_eq!(names.len(), 1);
        assert!(stage.join(&names[0]).is_dir());
        let staged = node_output::Staged {
            provision,
            principal: principal.try_clone().unwrap(),
            target,
            runtime,
            runner: PathBuf::from(runner),
            engine,
            policy,
            host,
        };
        node_output::run(staged, &journal).await;
        assert!(!stage.join(&names[0]).exists());
        release_principal(&mut principal, &mut child);
        return;
    }
    let mut command = noko_procrun::CommandSpec::new("/fixture");
    command.args = vec![sentinel.path().to_str().unwrap().into()];
    command.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(60));
    command.inherit_env = false;
    command.stdin = Some(Vec::new());
    let limits = ContainerLimits::default();
    let grant = noko_sandbox::mount_broker::HostNativeGrant::new(
        provision,
        target.clone(),
        engine.clone(),
        &command,
        &admitted,
        limits,
    )
    .unwrap_or_else(|_| panic!("binding staged grant failed"));
    grant
        .validate_request(&target, &engine, &command, &admitted, limits)
        .unwrap();
    assert_eq!(names.len(), 1);
    assert!(stage.join(&names[0]).is_dir());
    if let Some(recovery) = recovery {
        assert_eq!(runtime, ContainerRuntime::Podman);
        let (provision, _, config, workload, destinations) = grant.into_launch_parts();
        let control = EngineIoControl::new(Instant::now() + Duration::from_secs(15));
        let (attempt, witness) = provision
            .into_owned_attempt(&principal, config, control)
            .unwrap_or_else(|failure| panic!("attempt setup failed: {}", failure.error));
        let destinations: Vec<_> = destinations
            .iter()
            .map(|path| path.to_str().unwrap())
            .collect();
        let id = attempt
            .create_stopped_with_workload(
                &witness.bindings(),
                &destinations,
                &image,
                uid,
                gid,
                &workload,
            )
            .unwrap();
        if matches!(recovery, RecoveryPoint::Exited) {
            attempt.configure_output(1024, 1024, 2048).unwrap();
            attempt.start().unwrap();
            let deadline = Instant::now() + Duration::from_secs(10);
            while !matches!(attempt.poll_output().unwrap(), OutputPoll::Finished) {
                assert!(Instant::now() < deadline, "fixture output remained open");
            }
            loop {
                match attempt.observe(1024, 1024, 2048) {
                    Ok(observation) => {
                        assert_eq!(observation.exit_code, 0);
                        break;
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        assert!(Instant::now() < deadline, "fixture did not exit");
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    Err(error) => panic!("fixture observation failed: {error}"),
                }
            }
        }
        let lease = fs::read_dir(&journal)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .find(|name| name.starts_with("lease-"))
            .unwrap();
        let key = lease.strip_prefix("lease-").unwrap();
        let absence = journal.join(format!("absent-{key}"));
        let release = journal.join(format!("released-{key}"));
        assert!(!journal.join(format!("remove-{key}")).exists());
        assert!(!absence.exists());
        if matches!(recovery, RecoveryPoint::InitWithoutWitness) {
            // Recreate the durable boundary after the engine acknowledged
            // init and before the initialized witness was published.
            assert!(journal.join(format!("init-{key}")).is_file());
            assert!(!journal.join(format!("start-{key}")).exists());
            fs::remove_file(journal.join(format!("witness-{key}"))).unwrap();
        }
        drop(attempt);
        drop(witness);
        drop(custody);
        let mut reopened = Custody::open(&journal, 2).unwrap();
        let engine_session = engine.connect().unwrap();
        assert!(
            reopened
                .reconcile_orphan_stages(&root, key, &engine_session)
                .is_err(),
            "engine absence is required before stage retirement"
        );
        assert!(stage.join(&names[0]).is_dir());
        let graph_root = PathBuf::from(get("NOKO_D22_PODMAN_GRAPH_ROOT"));
        if matches!(recovery, RecoveryPoint::Exited) {
            let spec = graph_root
                .join("vfs-containers")
                .join(id.as_str())
                .join("userdata/config.json");
            let original = fs::read(&spec).unwrap();
            let mut tampered = original.clone();
            tampered.push(b'\n');
            fs::write(&spec, tampered).unwrap();
            let mismatch = reopened.reconcile_engine_removal(key, &engine);
            fs::write(&spec, original).unwrap();
            assert!(mismatch.is_err(), "a changed OCI digest must block removal");
            assert!(!absence.exists());
        }
        reopened.reconcile_engine_removal(key, &engine).unwrap();
        let record: serde_json::Value =
            serde_json::from_slice(&fs::read(&absence).unwrap()).unwrap();
        assert_eq!(record["container"], id.as_str());
        let cold: serde_json::Value =
            serde_json::from_slice(&fs::read(journal.join(format!("cold-{key}"))).unwrap())
                .unwrap();
        let layer = FullContainerId::new(cold["paths"]["vfs_layer"].as_str().unwrap()).unwrap();
        let residual = graph_root.join("vfs/dir").join(layer.as_str());
        fs::create_dir(&residual).unwrap();
        let replay = reopened.reconcile_engine_removal(key, &engine);
        fs::remove_dir(residual).unwrap();
        assert!(replay.is_err(), "residual engine storage must block replay");
        assert!(stage.join(&names[0]).is_dir());
        assert!(
            !release.exists(),
            "engine absence alone cannot release the stage"
        );
        let receipt = journal.join(format!("stage-{key}--{}", names[0]));
        let original = fs::read(&receipt).unwrap();
        let mut changed: serde_json::Value = serde_json::from_slice(&original).unwrap();
        changed["boot_id"] = serde_json::json!("00000000-0000-0000-0000-000000000000");
        fs::write(&receipt, serde_json::to_vec(&changed).unwrap()).unwrap();
        let mismatch = reopened.reconcile_orphan_stages(&root, key, &engine_session);
        fs::write(&receipt, original).unwrap();
        assert!(
            mismatch.is_err(),
            "a foreign boot identity must block retirement"
        );
        assert!(stage.join(&names[0]).is_dir());
        assert!(!release.exists());
        reopened
            .reconcile_orphan_stages(&root, key, &engine_session)
            .unwrap();
        assert!(!stage.join(&names[0]).exists());
        assert_eq!(fs::read(&release).unwrap(), fs::read(&absence).unwrap());
        reopened
            .reconcile_orphan_stages(&root, key, &engine_session)
            .unwrap();
        principal.write_all(b"x").unwrap();
        assert!(child.0.wait().unwrap().success());
        return;
    }
    let port = OwnedLinuxBrokerPort::new(grant, principal.try_clone().unwrap());
    let report = port
        .execute(LinuxBrokerExecution {
            target: &target,
            policy: &policy,
            host: &host,
            limits,
            command,
            engine: &engine,
            cancel: CancellationToken::new(),
            teardown_timeout: Duration::from_secs(1),
        })
        .await;
    assert_eq!(
        report.shutdown,
        ShutdownProof::ConfirmedStopped,
        "engine failure: {:?}",
        report.result.as_ref().err()
    );
    let result = report.result.expect("real engine execution");
    assert_eq!(
        result.exit_code,
        0,
        "stderr: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(result.stdout, b"d22-engine-ok\n");
    assert!(port.take_recovery().is_empty());
    assert!(!stage.join(&names[0]).exists());
    let records: Vec<_> = fs::read_dir(&journal)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    let container = records
        .iter()
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("container-")
        })
        .expect("container identity record");
    let identity: serde_json::Value =
        serde_json::from_slice(&fs::read(container).unwrap()).unwrap();
    let id = identity["container"].as_str().expect("full container ID");
    assert_eq!(id.len(), 64);
    let absent = records
        .iter()
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("absent-")
        })
        .expect("exact absence record");
    let absence_bytes = fs::read(absent).unwrap();
    let absence: serde_json::Value = serde_json::from_slice(&absence_bytes).unwrap();
    assert_eq!(absence["container"].as_str(), Some(id));
    if runtime == ContainerRuntime::Podman {
        let attempt = absence["attempt"].as_str().expect("engine attempt");
        let witness: serde_json::Value =
            serde_json::from_slice(&fs::read(journal.join(format!("witness-{attempt}"))).unwrap())
                .unwrap();
        assert_eq!(witness["container"], id);
        assert_eq!(witness["engine"], engine.generation().as_str());
        assert_eq!(witness["cleanup_paths"]["container_id"], id);
        let cold: serde_json::Value =
            serde_json::from_slice(&fs::read(journal.join(format!("cold-{attempt}"))).unwrap())
                .unwrap();
        assert_eq!(cold["attempt"], attempt);
        assert_eq!(cold["engine"], witness["engine"]);
        assert_eq!(cold["container"], id);
        assert_eq!(cold["paths"], witness["cleanup_paths"]);
        let release = journal.join(format!("released-{attempt}"));
        let release_bytes = fs::read(&release).unwrap();
        drop(port);
        drop(custody);
        let mut reopened = Custody::open(&journal, 2).unwrap();
        reopened.reconcile_engine_removal(attempt, &engine).unwrap();
        assert_eq!(fs::read(absent).unwrap(), absence_bytes);
        assert_eq!(fs::read(release).unwrap(), release_bytes);
    }
    println!("exact container {id} removed; stage {} retired", names[0]);
    release_principal(&mut principal, &mut child);
}

/// Signal the registered principal to exit and wait for it.
fn release_principal(principal: &mut UnixStream, child: &mut OwnedChild) {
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
