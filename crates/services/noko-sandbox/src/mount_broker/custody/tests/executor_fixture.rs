use super::*;
use crate::mount_broker::{EngineGeneration, FullContainerId, HostEngineConfig, ScopedAttempt};
use std::{
    io::{Read, Write},
    os::unix::net::{UnixListener, UnixStream},
    thread,
};

// This fixture replaces only the kernel mount witness. Journal, descriptor
// binding, authenticated socket transport and public executor remain real.
#[test]
fn public_executor_fences_lost_create_and_start_replies() {
    if rustix::process::getuid().as_raw() == 0 || rustix::process::getgid().as_raw() == 0 {
        return; // The executor intentionally refuses root guest credentials.
    }
    run(true, false);
    run(false, false);
    run(false, true);
}

fn run(lose_create: bool, expire: bool) {
    let temp = tempfile::Builder::new()
        .prefix("d22-lifecycle-")
        .tempdir_in(".")
        .unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let root = fs::canonicalize(temp.path()).unwrap();
    let journal = root.join("journal");
    let stage = root.join("stage");
    fs::create_dir(&journal).unwrap();
    fs::set_permissions(&journal, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::set_permissions(&stage, fs::Permissions::from_mode(0o700)).unwrap();
    let custody = fixture(&journal, 2);
    let mut lease = test_lease(&custody, &stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let source = &lease.request.entries[0].2;
    let binding = StageBinding {
        slot: 7,
        rights: Rights::ReadOnly,
        source: source.as_fd(),
    };
    let (principal, _peer) = UnixStream::pair().unwrap();
    let uid = rustix::process::getuid().as_raw();
    let gid = rustix::process::getgid().as_raw();
    let pid = rustix::process::getpid().as_raw_pid();
    let attempt_name = lease.authority.reservation.attempt.clone();
    let grant = Grant {
        synthetic_paths: Some(vec![stage.clone()]),
        stages: vec![],
        bindings: vec![(7, Rights::ReadOnly, stamp(source).unwrap())],
        authority: lease.authority,
        peer_uid: uid,
        peer_gid: rustix::process::getgid().as_raw(),
        peer_pid: pid,
    };
    let socket = root.join("engine.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
    let server = thread::spawn(move || serve(listener, lose_create));
    let config = HostEngineConfig::new(
        socket,
        uid,
        uid,
        EngineGeneration::new("synthetic").unwrap(),
    )
    .unwrap();
    let deadline =
        std::time::Instant::now() + std::time::Duration::from_secs(if expire { 2 } else { 30 });
    let control = crate::mount_broker::EngineIoControl::new(deadline);
    let executor =
        ScopedAttempt::new_with_control(grant, &principal, &config, control.clone()).unwrap();
    let image = format!("sha256:{}", "b".repeat(64));
    let workload = test_workload();
    let id = executor.create_stopped_with_workload(
        &[binding],
        &["/workspace"],
        &image,
        uid,
        gid,
        &workload,
    );
    if lose_create {
        assert!(id.is_err());
        let binding = StageBinding {
            slot: 7,
            rights: Rights::ReadOnly,
            source: source.as_fd(),
        };
        assert!(
            executor
                .create_stopped_with_workload(
                    &[binding],
                    &["/workspace"],
                    &image,
                    uid,
                    gid,
                    &test_workload()
                )
                .is_err()
        );
        assert!(!journal.join(format!("container-{attempt_name}")).exists());
    } else {
        assert_eq!(id.unwrap(), FullContainerId::new("a".repeat(64)).unwrap());
        let marker = fs::read_to_string(journal.join(format!("container-{attempt_name}"))).unwrap();
        assert!(marker.contains(&"a".repeat(64)));
        executor.configure_output(65536, 65536, 65536).unwrap();
        assert!(executor.start().is_err());
        assert!(executor.start().is_err());
        if expire {
            std::thread::sleep(
                deadline.saturating_duration_since(std::time::Instant::now())
                    + std::time::Duration::from_millis(5),
            );
        } else {
            control.cancel();
        }
        assert!(executor.remove_and_settle().is_ok());
        assert!(journal.join(format!("start-{attempt_name}")).exists());
    }
    drop(executor);
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    drop(custody);
    assert_eq!(
        fixture(&journal, 2)
            .journal
            .validate_records()
            .unwrap()
            .len(),
        2
    );
    let requests = server.join().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|r| r.starts_with("POST /v1.41/containers/create?name="))
            .count(),
        1
    );
    assert_eq!(
        requests
            .iter()
            .filter(|r| r.contains("/start HTTP/"))
            .count(),
        usize::from(!lose_create)
    );
}

// Exercise the helper session over the real journal and authenticated synthetic
// transport. Only the privileged mount witness is replaced by this fixture.
#[test]
fn helper_fences_lost_start_and_retains_failed_retirement() {
    use crate::mount_broker::{
        HelperChannel, HelperCommand, HelperLaunch, HelperReply, HelperSession, HostStageProvision,
        OwnedStageBinding,
    };
    use rustix::net::{
        AddressFamily, RecvFlags, SendFlags, SocketFlags, SocketType, recv, send, socketpair,
    };
    if rustix::process::getuid().as_raw() == 0 || rustix::process::getgid().as_raw() == 0 {
        return;
    }
    let temp = tempfile::Builder::new()
        .prefix("d22-lifecycle-")
        .tempdir_in(".")
        .unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let root = fs::canonicalize(temp.path()).unwrap();
    let journal = root.join("journal");
    let stage = root.join("stage");
    fs::create_dir(&journal).unwrap();
    fs::set_permissions(&journal, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::set_permissions(&stage, fs::Permissions::from_mode(0o700)).unwrap();
    let custody = fixture(&journal, 2);
    let mut lease = test_lease(&custody, &stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let source = &lease.request.entries[0].2;
    let binding = OwnedStageBinding {
        slot: 7,
        rights: Rights::ReadOnly,
        source: source.try_clone().unwrap(),
    };
    let stage_root = lease.authority.root.clone();
    let (principal, _peer) = UnixStream::pair().unwrap();
    let uid = rustix::process::getuid().as_raw();
    let gid = rustix::process::getgid().as_raw();
    let pid = rustix::process::getpid().as_raw_pid();
    let attempt_name = lease.authority.reservation.attempt.clone();
    let grant = Grant {
        synthetic_paths: Some(vec![stage.clone()]),
        stages: vec![],
        bindings: vec![(7, Rights::ReadOnly, stamp(source).unwrap())],
        authority: lease.authority,
        peer_uid: uid,
        peer_gid: rustix::process::getgid().as_raw(),
        peer_pid: pid,
    };
    let socket = root.join("engine.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
    let server = thread::spawn(move || serve(listener, false));
    let config = std::sync::Arc::new(
        HostEngineConfig::new(
            socket,
            uid,
            uid,
            EngineGeneration::new("synthetic").unwrap(),
        )
        .unwrap(),
    );
    let provision = HostStageProvision::new(grant, stage_root, vec![binding], (uid, gid, pid));
    let unavailable = std::sync::Arc::new(
        HostEngineConfig::new(
            root.join("missing.sock"),
            uid,
            uid,
            EngineGeneration::new("synthetic").unwrap(),
        )
        .unwrap(),
    );
    let control = || {
        crate::mount_broker::EngineIoControl::new(
            std::time::Instant::now() + std::time::Duration::from_secs(30),
        )
    };
    let failure = provision
        .into_owned_attempt(&principal, unavailable, control())
        .err()
        .unwrap();
    assert!(failure.provision.validate().is_ok());
    let (executor, witness) = failure
        .provision
        .into_owned_attempt(&principal, config, control())
        .unwrap();
    let image = format!("sha256:{}", "b".repeat(64));
    let bindings = witness.bindings();
    let destinations = ["/workspace"];
    let workload = super::super::Workload {
        argv: vec!["/bin/true".into()],
        env: vec![],
        working_dir: "/workspace".into(),
        memory_mib: 512,
        cpus: 1,
        pids: 128,
        stdin_len: None,
        stdin: None,
    };
    let session = HelperSession::new(
        executor,
        HelperLaunch {
            bindings: &bindings,
            destinations: &destinations,
            image: &image,
            workload: &workload,
            stdout_limit: 65536,
            stderr_limit: 65536,
            output_limit: 65536,
            uid,
            gid,
        },
    );
    let (client, socket) = socketpair(
        AddressFamily::UNIX,
        SocketType::SEQPACKET,
        SocketFlags::CLOEXEC,
        None,
    )
    .unwrap();
    let (bad_socket, _bad_peer) = socketpair(
        AddressFamily::UNIX,
        SocketType::STREAM,
        SocketFlags::CLOEXEC,
        None,
    )
    .unwrap();
    let rejected = HelperChannel::new(bad_socket, session).err().unwrap();
    assert_eq!(
        rustix::net::sockopt::socket_type(&rejected.socket).unwrap(),
        SocketType::STREAM
    );
    let mut channel = HelperChannel::new(socket, rejected.session).unwrap();
    let mut execute = |command: HelperCommand| {
        let packet = serde_json::to_vec(&command).unwrap();
        send(&client, &packet, SendFlags::empty()).unwrap();
        let reply = channel.process_one().unwrap();
        let mut bytes = [0; 64];
        let (n, _) = recv(&client, &mut bytes, RecvFlags::empty()).unwrap();
        assert_eq!(
            serde_json::from_slice::<HelperReply>(&bytes[..n]).unwrap(),
            reply
        );
        reply
    };
    for _ in 0..20 {
        assert_eq!(execute(HelperCommand::Settle), HelperReply::Denied);
        assert_eq!(execute(HelperCommand::Start), HelperReply::Denied);
    }
    assert_eq!(execute(HelperCommand::Create), HelperReply::Completed);
    assert_eq!(execute(HelperCommand::Create), HelperReply::Denied);
    assert_eq!(execute(HelperCommand::Start), HelperReply::Uncertain);
    assert_eq!(execute(HelperCommand::Start), HelperReply::Denied);
    // Cancellation drives exact removal, then attempts retirement. The synthetic
    // listener closes before retirement, so cleanup cannot be confirmed.
    assert_eq!(
        execute(HelperCommand::CancelAndRetire),
        HelperReply::Uncertain
    );
    let requests = server.join().unwrap();
    drop(execute);
    assert!(channel.take_retirement_failure().is_some());
    assert!(channel.process_one().is_err());
    assert!(journal.join(format!("start-{attempt_name}")).exists());
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    assert_eq!(
        requests
            .iter()
            .filter(|r| r.contains("/start HTTP/"))
            .count(),
        1
    );
}

fn serve(listener: UnixListener, lose_create: bool) -> Vec<String> {
    let mut requests = Vec::new();
    let mut created = None;
    let mut name = String::new();
    let expected = if lose_create { 4 } else { 10 };
    let mut removed = false;
    for _ in 0..expected {
        let (mut stream, _) = listener.accept().unwrap();
        let mut bytes = Vec::new();
        let end;
        loop {
            let mut chunk = [0; 2048];
            let n = stream.read(&mut chunk).unwrap();
            assert_ne!(n, 0);
            bytes.extend_from_slice(&chunk[..n]);
            if let Some(pos) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = std::str::from_utf8(&bytes[..pos]).unwrap();
                let len: usize = headers
                    .lines()
                    .find_map(|l| l.strip_prefix("Content-Length: "))
                    .unwrap()
                    .parse()
                    .unwrap();
                if bytes.len() >= pos + 4 + len {
                    end = pos + 4;
                    break;
                }
            }
        }
        let request = String::from_utf8(bytes.clone()).unwrap();
        let (status, body) = if request.starts_with("GET /version ") {
            (
                "200 OK",
                serde_json::json!({"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}).to_string(),
            )
        } else if request.starts_with("POST /v1.41/containers/create?name=") {
            name = request
                .split_whitespace()
                .nth(1)
                .unwrap()
                .split("?name=")
                .nth(1)
                .unwrap()
                .to_owned();
            if lose_create {
                requests.push(request);
                continue;
            }
            created = Some(serde_json::from_slice::<serde_json::Value>(&bytes[end..]).unwrap());
            (
                "201 Created",
                serde_json::json!({"Id":"a".repeat(64)}).to_string(),
            )
        } else if request.contains("/attach?stream=1&stdin=0&stdout=1&stderr=1 ") {
            requests.push(request);
            stream
                .write_all(b"HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
                .unwrap();
            continue;
        } else if request.starts_with("DELETE ") {
            removed = true;
            ("204 No Content", String::new())
        } else if request.starts_with("GET /v1.41/containers/") && removed {
            ("404 Not Found", String::new())
        } else if request.starts_with("GET /v1.41/containers/") {
            let config = created.as_ref().unwrap();
            ("200 OK", inspect_fixture(config, &name, "a").to_string())
        } else {
            assert!(request.contains("/start HTTP/"));
            requests.push(request);
            continue; // Deliberately lose the start reply.
        };
        requests.push(request);
        write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    }
    requests
}

#[test]
fn exact_removal_requires_acknowledgement_and_absence() {
    if rustix::process::getuid().as_raw() == 0 || rustix::process::getgid().as_raw() == 0 {
        return;
    }
    for mode in ["ack", "lost", "mismatch", "present"] {
        removal_case(mode);
    }
}

fn removal_case(mode: &'static str) {
    let temp = tempfile::Builder::new()
        .prefix("d22-remove-")
        .tempdir_in(".")
        .unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let root = fs::canonicalize(temp.path()).unwrap();
    let journal = root.join("journal");
    let stage = root.join("stage");
    fs::create_dir(&journal).unwrap();
    fs::set_permissions(&journal, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::set_permissions(&stage, fs::Permissions::from_mode(0o700)).unwrap();
    let custody = fixture(&journal, 2);
    let mut lease = test_lease(&custody, &stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let source = &lease.request.entries[0].2;
    let binding = StageBinding {
        slot: 7,
        rights: Rights::ReadOnly,
        source: source.as_fd(),
    };
    let (principal, _peer) = UnixStream::pair().unwrap();
    let uid = rustix::process::getuid().as_raw();
    let gid = rustix::process::getgid().as_raw();
    let pid = rustix::process::getpid().as_raw_pid();
    let attempt = lease.authority.reservation.attempt.clone();
    let grant = Grant {
        synthetic_paths: Some(vec![stage]),
        stages: vec![],
        bindings: vec![(7, Rights::ReadOnly, stamp(source).unwrap())],
        authority: lease.authority,
        peer_uid: uid,
        peer_gid: rustix::process::getgid().as_raw(),
        peer_pid: pid,
    };
    let socket = root.join("engine.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
    let server = thread::spawn(move || serve_removal(listener, mode));
    let config = HostEngineConfig::new(
        socket,
        uid,
        uid,
        EngineGeneration::new("synthetic").unwrap(),
    )
    .unwrap();
    let executor = ScopedAttempt::new(grant, &principal, &config).unwrap();
    let image = format!("sha256:{}", "b".repeat(64));
    executor
        .create_stopped_with_workload(
            &[binding],
            &["/workspace"],
            &image,
            uid,
            gid,
            &test_workload(),
        )
        .unwrap();
    assert_eq!(executor.remove_and_settle().is_ok(), mode == "ack");
    assert!(journal.join(format!("remove-{attempt}")).exists());
    assert_eq!(
        journal.join(format!("absent-{attempt}")).exists(),
        mode == "ack"
    );
    // Retrying the exact ID is safe after either an acknowledgement or a lost reply.
    assert_eq!(
        executor.remove_and_settle().is_ok(),
        matches!(mode, "ack" | "mismatch")
    );
    drop(executor);
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
    drop(custody);
    assert_eq!(
        fixture(&journal, 2)
            .journal
            .validate_records()
            .unwrap()
            .len(),
        2
    );
    let requests = server.join().unwrap();
    assert_eq!(
        requests.iter().filter(|r| r.starts_with("DELETE ")).count(),
        2
    );
    {
        assert!(requests.iter().any(|r| r.starts_with(&format!(
            "DELETE /v1.41/containers/{}?force=1 ",
            "a".repeat(64)
        ))));
    }
}

fn serve_removal(listener: UnixListener, mode: &str) -> Vec<String> {
    let count = match mode {
        "ack" | "present" => 10,
        "lost" => 8,
        _ => 10,
    };
    let mut requests = Vec::new();
    let mut config = None;
    let mut name = String::new();
    let mut inspections = 0;
    for _ in 0..count {
        let (mut stream, _) = listener.accept().unwrap();
        let mut bytes = Vec::new();
        let end = loop {
            let mut chunk = [0; 2048];
            let n = stream.read(&mut chunk).unwrap();
            assert_ne!(n, 0);
            bytes.extend_from_slice(&chunk[..n]);
            if let Some(pos) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = std::str::from_utf8(&bytes[..pos]).unwrap();
                let len: usize = headers
                    .lines()
                    .find_map(|l| l.strip_prefix("Content-Length: "))
                    .unwrap()
                    .parse()
                    .unwrap();
                if bytes.len() >= pos + 4 + len {
                    break pos + 4;
                }
            }
        };
        let request = String::from_utf8(bytes.clone()).unwrap();
        let (status, body) = if request.starts_with("GET /version ") {
            (
                "200 OK",
                serde_json::json!({"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}).to_string(),
            )
        } else if request.starts_with("POST /v1.41/containers/create?name=") {
            name = request
                .split_whitespace()
                .nth(1)
                .unwrap()
                .split("?name=")
                .nth(1)
                .unwrap()
                .to_owned();
            config = Some(serde_json::from_slice::<serde_json::Value>(&bytes[end..]).unwrap());
            (
                "201 Created",
                serde_json::json!({"Id":"a".repeat(64)}).to_string(),
            )
        } else if request.starts_with("GET /v1.41/containers/") {
            inspections += 1;
            if inspections >= 2 && (mode == "ack" || (mode == "mismatch" && inspections >= 3)) {
                ("404 Not Found", String::new())
            } else {
                let config = config.as_ref().unwrap();
                let id = if mode == "mismatch" && inspections == 2 {
                    "c"
                } else {
                    "a"
                };
                ("200 OK", inspect_fixture(config, &name, id).to_string())
            }
        } else {
            assert!(request.starts_with("DELETE "));
            if mode == "lost" {
                requests.push(request);
                continue;
            }
            ("204 No Content", String::new())
        };
        requests.push(request);
        write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    }
    requests
}

fn test_workload() -> super::super::Workload {
    super::super::Workload {
        argv: vec!["/bin/true".into()],
        env: vec![],
        working_dir: "/workspace".into(),
        memory_mib: 512,
        cpus: 1,
        pids: 128,
        stdin_len: None,
        stdin: None,
    }
}

fn inspect_fixture(config: &serde_json::Value, name: &str, id: &str) -> serde_json::Value {
    let mount = &config["HostConfig"]["Mounts"][0];
    let mut host = config["HostConfig"].clone();
    for field in [
        "CapAdd",
        "Binds",
        "VolumesFrom",
        "Devices",
        "DeviceRequests",
    ] {
        host[field] = serde_json::Value::Null;
    }
    for field in ["PidMode", "UTSMode", "UsernsMode", "CgroupParent"] {
        host[field] = serde_json::json!("");
    }
    host["IpcMode"] = serde_json::json!("private");
    for field in ["CpuPeriod", "CpuQuota", "CpuShares"] {
        host[field] = serde_json::json!(0);
    }
    host["CpusetCpus"] = serde_json::json!("");
    serde_json::json!({"Id":id.repeat(64), "Name":format!("/{name}"), "Image":config["Image"], "Config":config,
        "State":{"Status":"created"}, "HostConfig":host,
        "Mounts":[{"Type":"bind", "Source":mount["Source"], "Destination":mount["Target"], "RW":false, "Propagation":"rprivate"}]})
}

#[test]
fn withheld_create_preserves_custody_on_cancel_and_deadline() {
    use crate::mount_broker::EngineIoControl;
    use std::time::{Duration, Instant};
    if rustix::process::getuid().as_raw() == 0 || rustix::process::getgid().as_raw() == 0 {
        return;
    }
    for cancel in [true, false] {
        let temp = tempfile::Builder::new()
            .prefix("d22-interrupt-")
            .tempdir_in(".")
            .unwrap();
        fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let journal = root.join("journal");
        let stage = root.join("stage");
        fs::create_dir(&journal).unwrap();
        fs::set_permissions(&journal, fs::Permissions::from_mode(0o700)).unwrap();
        fs::create_dir(&stage).unwrap();
        fs::set_permissions(&stage, fs::Permissions::from_mode(0o700)).unwrap();
        let custody = fixture(&journal, 2);
        let mut lease = test_lease(&custody, &stage);
        lease.authority.root_stamp = lease.authority.root.authority().unwrap();
        let source = &lease.request.entries[0].2;
        let binding = StageBinding {
            slot: 7,
            rights: Rights::ReadOnly,
            source: source.as_fd(),
        };
        let (principal, _peer) = UnixStream::pair().unwrap();
        let uid = rustix::process::getuid().as_raw();
        let gid = rustix::process::getgid().as_raw();
        let grant = Grant {
            synthetic_paths: Some(vec![stage]),
            stages: vec![],
            bindings: vec![(7, Rights::ReadOnly, stamp(source).unwrap())],
            authority: lease.authority,
            peer_uid: uid,
            peer_gid: gid,
            peer_pid: rustix::process::getpid().as_raw_pid(),
        };
        let path = root.join("engine.sock");
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let control =
            EngineIoControl::new(Instant::now() + Duration::from_secs(if cancel { 5 } else { 1 }));
        let server_control = control.clone();
        let server = thread::spawn(move || {
            for index in 0..3 {
                let (mut socket, _) = listener.accept().unwrap();
                let mut bytes = Vec::new();
                loop {
                    let mut chunk = [0; 2048];
                    let n = socket.read(&mut chunk).unwrap();
                    assert_ne!(n, 0);
                    bytes.extend_from_slice(&chunk[..n]);
                    if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                        let header = std::str::from_utf8(&bytes[..end]).unwrap();
                        let len: usize = header
                            .lines()
                            .find_map(|l| l.strip_prefix("Content-Length: "))
                            .unwrap()
                            .parse()
                            .unwrap();
                        if bytes.len() >= end + 4 + len {
                            break;
                        }
                    }
                }
                if index < 2 {
                    let body = r#"{"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}"#;
                    write!(
                        socket,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                    .unwrap();
                } else {
                    assert!(bytes.starts_with(b"POST /v1.41/containers/create?name="));
                    if cancel {
                        server_control.cancel();
                    }
                    let mut end = [0];
                    assert_eq!(socket.read(&mut end).unwrap(), 0);
                }
            }
        });
        let config =
            HostEngineConfig::new(path, uid, uid, EngineGeneration::new("synthetic").unwrap())
                .unwrap();
        let attempt = ScopedAttempt::new_with_control(grant, &principal, &config, control).unwrap();
        let image = format!("sha256:{}", "b".repeat(64));
        let error = attempt
            .create_stopped_with_workload(
                &[binding],
                &["/workspace"],
                &image,
                uid,
                gid,
                &test_workload(),
            )
            .unwrap_err();
        assert_eq!(
            error.kind(),
            if cancel {
                std::io::ErrorKind::ConnectionAborted
            } else {
                std::io::ErrorKind::TimedOut
            }
        );
        drop(attempt);
        server.join().unwrap();
        assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
        drop(custody);
        assert_eq!(
            fixture(&journal, 2)
                .journal
                .validate_records()
                .unwrap()
                .len(),
            2
        );
    }
}
