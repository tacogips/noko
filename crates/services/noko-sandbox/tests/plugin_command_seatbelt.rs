#![cfg(target_os = "macos")]

use std::{
    fs,
    io::ErrorKind,
    net::{Ipv4Addr, TcpListener},
    os::unix::{
        fs::{MetadataExt, PermissionsExt},
        net::UnixListener,
    },
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime},
};

use noko_fsafe::Identity;
use noko_procrun::{CommandSpec, ProcrunError, RunResult, StreamKind, SystemProcessRunner};
use noko_sandbox::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    prepare_plugin_command_launch,
};
use tokio_util::sync::CancellationToken;

type OutputCallback = Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>;

struct Fixture {
    _temp: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let base = temp.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let work = base.join("plugin-root");
        for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
            fs::create_dir(path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        };
        Self {
            _temp: temp,
            host,
            policy,
        }
    }

    fn script(&self, name: &str, body: &str) -> PathBuf {
        let path = self.policy.working_dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        path
    }

    async fn run(
        &self,
        mut command: CommandSpec,
        output: Option<OutputCallback>,
    ) -> Result<RunResult, ProcrunError> {
        if command.deadline.is_none() {
            command.deadline = Some((SystemTime::now() + Duration::from_secs(15)).into());
        }
        let metadata = fs::metadata(&command.path).unwrap();
        let identity = Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        let runner = SystemProcessRunner;
        let prepared = prepare_plugin_command_launch(
            &self.policy,
            &self.host,
            command,
            identity,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        prepared
            .run_with_command_environment(
                vec![("NOKO_PLUGIN_ID".into(), "fixture-plugin".into())],
                output,
                &runner,
                CancellationToken::new(),
            )
            .await
    }
}

fn stdout_capture() -> (Arc<Mutex<Vec<u8>>>, OutputCallback) {
    let bytes = Arc::new(Mutex::new(Vec::new()));
    let captured = Arc::clone(&bytes);
    let callback: OutputCallback = Arc::new(move |stream, chunk| {
        if stream == StreamKind::Stdout {
            captured.lock().unwrap().extend_from_slice(chunk);
        }
    });
    (bytes, callback)
}

#[tokio::test]
async fn exit_status_and_environment_are_confined() {
    if std::env::var_os("NOKO_TEST_HOST_ONLY_P7_15D").is_none() {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "exit_status_and_environment_are_confined",
                "--nocapture",
            ])
            .env("NOKO_TEST_HOST_ONLY_P7_15D", "host-only-fixture")
            .status()
            .unwrap();
        assert!(status.success());
        return;
    }
    let fixture = Fixture::new();
    let script = fixture.script("exit", "exit 37");
    assert_eq!(
        fixture
            .run(CommandSpec::new(script), None)
            .await
            .unwrap()
            .exit_code,
        37
    );
    let (bytes, callback) = stdout_capture();
    let result = fixture
        .run(
            CommandSpec::new(fixture.script("environment", "exec /usr/bin/env")),
            Some(callback),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    let output = String::from_utf8(bytes.lock().unwrap().clone()).unwrap();
    assert!(
        output
            .lines()
            .any(|line| line == format!("HOME={}", fixture.host.state_dir.join("home").display()))
    );
    assert!(
        output
            .lines()
            .any(|line| line == "NOKO_PLUGIN_ID=fixture-plugin")
    );
    for key in [
        "NOKO_PLUGIN_AUTH_TOKEN",
        "NOKO_SOCKET_PATH",
        "NOKO_API_URL",
        "NOKO_TEST_HOST_ONLY_P7_15D",
    ] {
        assert!(
            !output
                .lines()
                .any(|line| line.starts_with(&format!("{key}=")))
        );
    }
}

#[tokio::test]
async fn stdin_round_trips_and_large_output_streams_intact() {
    let fixture = Fixture::new();
    for input in [b"fixture stdin\n".to_vec(), vec![b'x'; 2 * 1024 * 1024]] {
        let (bytes, callback) = stdout_capture();
        let mut command = CommandSpec::new(fixture.script("cat", "exec /bin/cat"));
        command.stdin = Some(input.clone());
        command.output_limit = None;
        let result = fixture.run(command, Some(callback)).await.unwrap();
        assert_eq!(result.exit_code, 0);
        assert_eq!(*bytes.lock().unwrap(), input);
    }
}

#[tokio::test]
async fn explicit_cwd_read_grant_is_confined() {
    let mut fixture = Fixture::new();
    let cwd = fixture._temp.path().canonicalize().unwrap().join("granted");
    fs::create_dir(&cwd).unwrap();
    fs::write(cwd.join("data"), b"cwd grant\n").unwrap();
    fixture.policy.read_paths.push(cwd.clone());
    let script = fixture.script("read-cwd", "/bin/cat data");
    let metadata = fs::metadata(&script).unwrap();
    let runner = SystemProcessRunner;
    let prepared = noko_sandbox::PreparedPluginCommandLaunch::prepare_with_cwd(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new(script),
        Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        },
        &runner,
        CancellationToken::new(),
        Some(&cwd),
    )
    .await
    .unwrap();
    let (bytes, callback) = stdout_capture();
    let result = prepared
        .run_with_command_environment(vec![], Some(callback), &runner, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(*bytes.lock().unwrap(), b"cwd grant\n");
}

#[tokio::test]
async fn read_grant_around_plugin_root_keeps_it_read_only() {
    let mut fixture = Fixture::new();
    let cwd = fixture._temp.path().canonicalize().unwrap().join("project");
    fs::create_dir(&cwd).unwrap();
    let plugin_root = cwd.join("plugin");
    fs::rename(&fixture.policy.working_dir, &plugin_root).unwrap();
    fixture.policy.working_dir = plugin_root.clone();
    fixture.policy.read_paths.push(cwd.clone());
    fs::write(cwd.join("data"), b"cwd grant\n").unwrap();
    let script = fixture.script(
        "read-cwd",
        "if echo blocked > plugin/blocked 2>/dev/null; then exit 42; fi\n/bin/cat data",
    );
    let metadata = fs::metadata(&script).unwrap();
    let runner = SystemProcessRunner;
    let prepared = noko_sandbox::PreparedPluginCommandLaunch::prepare_with_cwd(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new(script),
        Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        },
        &runner,
        CancellationToken::new(),
        Some(&cwd),
    )
    .await
    .unwrap();
    let (bytes, callback) = stdout_capture();
    let result = prepared
        .run_with_command_environment(vec![], Some(callback), &runner, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(*bytes.lock().unwrap(), b"cwd grant\n");
    assert!(!plugin_root.join("blocked").exists());
}

#[tokio::test]
async fn owner_files_and_plugin_writes_are_denied_state_writes_succeed() {
    let fixture = Fixture::new();
    let operator = fixture.host.app_root.join("operator");
    fs::create_dir(&operator).unwrap();
    let secret = operator.join("control.secret");
    fs::write(&secret, b"fixture secret").unwrap();
    let denied_read = fixture.script("read", &format!("/bin/cat '{}'", secret.display()));
    assert_ne!(
        fixture
            .run(CommandSpec::new(denied_read), None)
            .await
            .unwrap()
            .exit_code,
        0
    );
    let denied_write = fixture.script("write-plugin", "echo fixture > blocked");
    assert_ne!(
        fixture
            .run(CommandSpec::new(denied_write), None)
            .await
            .unwrap()
            .exit_code,
        0
    );
    assert!(!fixture.policy.working_dir.join("blocked").exists());
    let state_file = fixture.host.state_dir.join("allowed");
    let allowed = fixture.script(
        "write-state",
        &format!("echo fixture > '{}'", state_file.display()),
    );
    assert_eq!(
        fixture
            .run(CommandSpec::new(allowed), None)
            .await
            .unwrap()
            .exit_code,
        0
    );
    assert_eq!(fs::read(state_file).unwrap(), b"fixture\n");
}

#[tokio::test]
async fn tcp_and_plugin_socket_connections_are_denied() {
    let fixture = Fixture::new();
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let nc = fixture.script("nc", "exec /usr/bin/nc \"$@\"");
    let mut tcp = CommandSpec::new(nc.clone());
    tcp.args = vec![
        "-z".into(),
        "-w".into(),
        "1".into(),
        "127.0.0.1".into(),
        listener.local_addr().unwrap().port().to_string(),
    ];
    assert_ne!(fixture.run(tcp, None).await.unwrap().exit_code, 0);
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    let socket = fixture.host.app_root.join("plugin/plugin-api.sock");
    fs::create_dir(socket.parent().unwrap()).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut unix = CommandSpec::new(nc);
    unix.args = vec![
        "-U".into(),
        "-w".into(),
        "1".into(),
        socket.to_str().unwrap().into(),
    ];
    assert_ne!(fixture.run(unix, None).await.unwrap().exit_code, 0);
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
}

#[tokio::test]
async fn sleep_obeys_deadline() {
    let fixture = Fixture::new();
    let sleep = fixture.script("sleep", "exec /bin/sleep \"$@\"");
    let mut command = CommandSpec::new(&sleep);
    command.args.push("30".into());
    let deadline = SystemTime::now() + Duration::from_secs(12);
    command.deadline = Some(deadline.into());
    let metadata = fs::metadata(&sleep).unwrap();
    let runner = SystemProcessRunner;
    let prepared = prepare_plugin_command_launch(
        &fixture.policy,
        &fixture.host,
        command,
        Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        },
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let remaining = deadline.duration_since(SystemTime::now()).unwrap();
    if let Some(wait) = remaining.checked_sub(Duration::from_secs(2)) {
        tokio::time::sleep(wait).await;
    }
    let started = Instant::now();
    let result = prepared
        .run_with_command_environment(vec![], None, &runner, CancellationToken::new())
        .await;
    assert!(matches!(result, Err(ProcrunError::Timeout)));
    assert!(started.elapsed() < Duration::from_secs(10));
}

#[tokio::test]
async fn state_writer_cannot_replace_another_launchs_staged_executable() {
    use noko_sandbox::StagedExecutable;

    let fixture = Fixture::new();
    let victim = fixture.script("victim", "printf verified");
    let metadata = fs::metadata(&victim).unwrap();
    let staged = StagedExecutable::create(
        &victim,
        Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        },
        &fixture.host.app_root,
    )
    .unwrap();
    let attacker = fixture.script(
        "attacker",
        "printf permitted > \"$2/written\"\nrm -f \"$1\" 2>/dev/null || true\nprintf swapped > \"$1\" 2>/dev/null || true\nexit 0",
    );
    let mut command = CommandSpec::new(attacker);
    command
        .args
        .push(staged.path().to_str().unwrap().to_owned());
    command
        .args
        .push(fixture.host.state_dir.to_str().unwrap().to_owned());
    let result = fixture.run(command, None).await.unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(
        fs::read(fixture.host.state_dir.join("written")).unwrap(),
        b"permitted"
    );
    assert_eq!(
        fs::read(staged.path()).unwrap(),
        b"#!/bin/sh\nprintf verified\n"
    );
}
