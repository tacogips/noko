#![cfg(target_os = "macos")]

use std::{
    fs,
    io::{ErrorKind, Write},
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
use noko_procrun::{CommandSpec, ProcrunError, SystemProcessRunner};
use noko_sandbox::{
    HostPaths, NetworkPolicy, PluginRootAccess, PluginStreamOutput, SandboxBackend,
    SandboxIpcProfile, SandboxPolicy, StreamRunResult, prepare_plugin_launch,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

const BEARER: &str = "noko_plg_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ";
const SECRET: &str = "synthetic-secret-value";

type Lines = Arc<Mutex<Vec<Vec<u8>>>>;

struct Fixture {
    _temp: tempfile::TempDir,
    _socket: UnixListener,
    host: HostPaths,
    policy: SandboxPolicy,
}

impl Fixture {
    fn new(network: NetworkPolicy) -> Self {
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
        let socket_path = host.app_root.join("plugin/plugin-api.sock");
        fs::create_dir(socket_path.parent().unwrap()).unwrap();
        let socket = UnixListener::bind(socket_path).unwrap();
        let policy = SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::PluginIpc,
            network,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        };
        Self {
            _temp: temp,
            _socket: socket,
            host,
            policy,
        }
    }

    fn script(&self, body: &str) -> PathBuf {
        let path = self.policy.working_dir.join("plugin-script");
        fs::write(&path, format!("#!/bin/bash\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        path
    }

    async fn run(
        &self,
        path: PathBuf,
        granted: Vec<(String, Zeroizing<String>)>,
        lines: Lines,
        delay: Duration,
        cancel: CancellationToken,
    ) -> Result<StreamRunResult, ProcrunError> {
        let mut command = CommandSpec::new(&path);
        command.deadline = Some((SystemTime::now() + Duration::from_secs(30)).into());
        command
            .env
            .push(("HOST_ONLY_P7_26D".into(), "synthetic-host-only".into()));
        let metadata = fs::metadata(&path).unwrap();
        let identity = Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        let runner = SystemProcessRunner;
        let prepared = prepare_plugin_launch(
            &self.policy,
            &self.host,
            command,
            PluginRootAccess::ReadOnly,
            identity,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let output = PluginStreamOutput {
            sink: Arc::new(move |line| {
                std::thread::sleep(delay);
                lines.lock().unwrap().push(line.to_vec());
                true
            }),
            max_line_bytes: 4096,
        };
        prepared
            .run_streaming_with_plugin_environment(
                vec![("NOKO_PLUGIN_ID".into(), "fixture-plugin".into())],
                granted,
                BEARER,
                output,
                &runner,
                cancel,
            )
            .await
    }
}

fn granted(name: &str, value: &str) -> (String, Zeroizing<String>) {
    (name.into(), Zeroizing::new(value.into()))
}

fn lines() -> Lines {
    Arc::new(Mutex::new(Vec::new()))
}

#[tokio::test]
async fn allowed_egress_streams_all_lines_in_order_with_backpressure() {
    let fixture = Fixture::new(NetworkPolicy::EgressAllowed);
    let script = fixture.script("exec 3<>/dev/tcp/127.0.0.1/$PORT; cat <&3");
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    listener.set_nonblocking(true).unwrap();
    let server = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(25);
        let mut stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error)
                    if error.kind() == ErrorKind::WouldBlock && Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("upstream accept failed: {error}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        for index in 0..100 {
            writeln!(stream, "{{\"index\":{index}}}").unwrap();
        }
    });
    let captured = lines();
    let result = fixture
        .run(
            script,
            vec![granted("PORT", &port)],
            captured.clone(),
            Duration::from_millis(5),
            CancellationToken::new(),
        )
        .await;
    server.join().unwrap();
    let result = result.unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.delivered_lines, 100);
    let expected: Vec<Vec<u8>> = (0..100)
        .map(|i| format!("{{\"index\":{i}}}").into_bytes())
        .collect();
    assert_eq!(*captured.lock().unwrap(), expected);
}

#[tokio::test]
async fn denied_egress_cannot_connect() {
    let fixture = Fixture::new(NetworkPolicy::Denied);
    let script = fixture.script("exec 3<>/dev/tcp/127.0.0.1/$PORT; cat <&3");
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let result = fixture
        .run(
            script,
            vec![granted("PORT", &port)],
            lines(),
            Duration::ZERO,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_ne!(result.exit_code, 0);
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
}

#[tokio::test]
async fn bearer_and_granted_secret_are_redacted() {
    let fixture = Fixture::new(NetworkPolicy::Denied);
    let script = fixture.script("echo \"$NOKO_PLUGIN_AUTH_TOKEN $SECRET_X\"");
    let captured = lines();
    let result = fixture
        .run(
            script,
            vec![granted("SECRET_X", SECRET)],
            captured.clone(),
            Duration::ZERO,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    let text = String::from_utf8(captured.lock().unwrap()[0].clone()).unwrap();
    assert!(text.contains("[REDACTED]"));
    assert!(!text.contains(BEARER));
    assert!(!text.contains(SECRET));
}

#[tokio::test]
async fn granted_environment_is_present_and_host_environment_is_absent() {
    let fixture = Fixture::new(NetworkPolicy::Denied);
    let captured = lines();
    let result = fixture
        .run(
            PathBuf::from("/usr/bin/env"),
            vec![granted("SECRET_X", SECRET)],
            captured.clone(),
            Duration::ZERO,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    let output = captured.lock().unwrap();
    assert!(output.iter().any(|line| line.starts_with(b"SECRET_X=")));
    assert!(
        output
            .iter()
            .any(|line| line.starts_with(b"NOKO_PLUGIN_ID="))
    );
    assert!(
        !output
            .iter()
            .any(|line| line.starts_with(b"HOST_ONLY_P7_26D="))
    );
}

#[tokio::test]
async fn exit_status_is_preserved() {
    let fixture = Fixture::new(NetworkPolicy::Denied);
    let script = fixture.script("exit 4");
    let result = fixture
        .run(
            script,
            vec![],
            lines(),
            Duration::ZERO,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 4);
}

#[tokio::test]
async fn external_cancellation_stops_the_process() {
    let fixture = Fixture::new(NetworkPolicy::Denied);
    let script = fixture.script("sleep 30");
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let started = Instant::now();
    let (result, ()) = tokio::join!(
        fixture.run(script, vec![], lines(), Duration::ZERO, cancel),
        async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            trigger.cancel();
        }
    );
    assert!(matches!(result, Err(ProcrunError::Cancelled)));
    assert!(started.elapsed() < Duration::from_secs(10));
}
