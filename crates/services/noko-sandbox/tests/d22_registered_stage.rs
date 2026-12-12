#![forbid(unsafe_code)]
#![cfg(target_os = "linux")]

//! Native privileged staging prerequisite for the D22 service fixture.
use noko_sandbox::{
    ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy, WorkflowContainer,
    mount_broker::{Custody, DirectorySlot, Rights, receive},
    mount_stage::MountStageRoot,
    validate_sandbox_policy,
};
use rustix::{
    fs::{AtFlags, CWD, Mode, OFlags, ResolveFlags, StatxFlags, openat2, statx},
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
        unix::{fs::PermissionsExt, net::UnixListener},
    },
    path::PathBuf,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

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
p.settimeout(60)
p.recv(1)
"#;

#[test]
#[ignore = "requires root, an explicitly provisioned protected stage, and a registered non-root principal"]
fn real_registered_principal_and_stage_retirement() {
    let get = |name: &str| std::env::var(name).expect(name);
    let uid: u32 = get("NOKO_D22_PRINCIPAL_UID").parse().unwrap();
    let gid: u32 = get("NOKO_D22_PRINCIPAL_GID").parse().unwrap();
    assert_ne!(uid, 0);
    let source = PathBuf::from(get("NOKO_D22_SOURCE"));
    let stage = PathBuf::from(get("NOKO_D22_STAGE"));
    let journal = PathBuf::from(get("NOKO_D22_JOURNAL"));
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
    let image = format!("sha256:{}", "a".repeat(64));
    let runner = PathBuf::from("/usr/bin/docker");
    let mut inventory = ContainerInventory::default();
    inventory
        .register(ContainerRuntime::Docker, runner.clone(), [image.clone()])
        .unwrap();
    let registry = ContainerRegistry::parse_toml(&format!(
        "default='fixture'\n[profiles.fixture]\nruntime='docker'\nimage='{image}'\nrunnerPath='/usr/bin/docker'\n"
    )).unwrap();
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
    let engine = std::sync::Arc::new(
        noko_sandbox::mount_broker::HostEngineConfig::new(
            stage.parent().unwrap().join("engine.sock"),
            0,
            0,
            noko_sandbox::mount_broker::EngineGeneration::new("fixture").unwrap(),
        )
        .unwrap(),
    );
    let mut command = noko_procrun::CommandSpec::new("/fixture");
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
    let (grant, _, _) = grant.into_provision().into_parts();
    assert_eq!(names.len(), 1);
    let attached = stage.join(&names[0]);
    assert!(attached.is_dir());
    let unique_mount = StatxFlags::from_bits_retain(0x4000);
    let current = statx(
        CWD,
        &attached,
        AtFlags::SYMLINK_NOFOLLOW,
        unique_mount | StatxFlags::INO,
    );
    if let Ok(current) = current
        && StatxFlags::from_bits_retain(current.stx_mask).contains(unique_mount)
    {
        let suffix = format!("--{}", names[0]);
        let receipts: Vec<_> = fs::read_dir(&journal)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|entry| {
                let name = entry.file_name().unwrap().to_string_lossy();
                name.starts_with("stage-") && name.ends_with(&suffix)
            })
            .collect();
        assert_eq!(receipts.len(), 1);
        let receipt: serde_json::Value =
            serde_json::from_slice(&fs::read(&receipts[0]).unwrap()).unwrap();
        assert_eq!(receipt["stage"], names[0]);
        assert_eq!(receipt["detached"]["unique_mount_id"], current.stx_mnt_id);
        assert_eq!(receipt["detached"]["identity"]["ino"], current.stx_ino);
        assert_eq!(
            fs::metadata(&receipts[0]).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    for mut witness in grant.into_cleanup() {
        witness.retry().unwrap();
    }
    assert!(!attached.exists());
    drop(custody);
    let _reopened = Custody::open(&journal, 2).unwrap();
    principal.write_all(b"x").unwrap();
    loop {
        if let Some(status) = child.0.try_wait().unwrap() {
            assert!(status.success());
            break;
        }
        assert!(Instant::now() < deadline, "principal did not exit");
        std::thread::sleep(Duration::from_millis(10));
    }
}
