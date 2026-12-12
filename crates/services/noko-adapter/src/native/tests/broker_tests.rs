#![forbid(unsafe_code)]

use super::*;
use crate::{
    LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport, bind_native_node,
};
use noko_sandbox::{
    ContainerRuntime, DefaultContainerOverrides,
    mount_broker::{EngineGeneration, HostEngineConfig},
};
use std::{
    io::{Read, Write},
    os::unix::{
        fs::{MetadataExt, PermissionsExt},
        net::UnixListener,
    },
};

struct Port(Arc<Mutex<Vec<String>>>, ShutdownProof);
impl LinuxBrokerPort for Port {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        self.0.lock().unwrap().push(request.target.image().into());
        let shutdown = self.1;
        Box::pin(async move {
            LinuxBrokerReport {
                result: Ok(RunResult::default()),
                shutdown,
            }
        })
    }
}

/// A local socket answering engine version negotiation `connections` times.
struct FakeEngine {
    authority: Arc<HostEngineConfig>,
    directory: PathBuf,
    server: std::thread::JoinHandle<()>,
}
impl FakeEngine {
    fn start(connections: usize) -> Self {
        let directory = std::env::current_dir()
            .unwrap()
            .join(format!("d22-port-fixture-{}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
        let socket = directory.join("engine.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
        let server = std::thread::spawn(move || {
            for _ in 0..connections {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(std::time::Duration::from_secs(2)))
                    .unwrap();
                let mut header = Vec::new();
                while !header.ends_with(b"\r\n\r\n") && header.len() < 4096 {
                    let mut byte = [0];
                    stream.read_exact(&mut byte).unwrap();
                    header.push(byte[0]);
                }
                assert!(header.ends_with(b"\r\n\r\n"));
                let body = r#"{"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}"#;
                write!(
                    stream,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{}",
                    body.len(),
                    body
                )
                .unwrap();
            }
        });
        let uid = fs::metadata(&socket).unwrap().uid();
        let authority = Arc::new(
            HostEngineConfig::new(socket, uid, uid, EngineGeneration::new("fixture").unwrap())
                .unwrap(),
        );
        Self {
            authority,
            directory,
            server,
        }
    }

    fn finish(self) {
        self.server.join().unwrap();
        fs::remove_dir_all(self.directory).unwrap();
    }
}

/// Emits one JSONL record holding `data` bytes. It retains at most the requested
/// stdout limit, unless `excess` bytes are to be returned beyond that limit.
struct RecordPort {
    data: usize,
    excess: Option<usize>,
}
impl LinuxBrokerPort for RecordPort {
    fn execute<'a>(
        &'a self,
        request: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        let limit = usize::try_from(request.command.stdout_limit.unwrap()).unwrap();
        let mut stdout = format!("{{\"data\":\"{}\"}}\n", "x".repeat(self.data)).into_bytes();
        let truncated = stdout.len() > limit;
        match self.excess {
            Some(excess) => stdout.resize(limit + excess, b' '),
            None => stdout.truncate(limit),
        }
        Box::pin(async move {
            LinuxBrokerReport {
                result: Ok(RunResult {
                    stdout,
                    truncated,
                    ..RunResult::default()
                }),
                shutdown: ShutdownProof::ConfirmedStopped,
            }
        })
    }
}

#[test]
fn brokered_node_output_uses_the_node_limits() {
    run_quarantine_test_in_child("native::tests::broker_tests::broker_output_limits_in_child");
}

#[tokio::test]
#[ignore = "parent brokered_node_output_uses_the_node_limits runs this in a child with --ignored"]
async fn broker_output_limits_in_child() {
    let f = Fixture::new();
    let (config, inventory) = binding_tests::setup(&f);
    let mut adapter = bind_native_node(
        &json!({"nodeType":"container","container":{"command":["/bin/cat"]}}),
        config,
        &DefaultContainerOverrides::default(),
        &inventory,
    )
    .unwrap();
    let over = usize::try_from(noko_sandbox::MAX_STDIO_STDOUT).unwrap();
    let cases = [
        (63 * 1024, None, None),
        (65 * 1024, None, None),
        (over, None, Some("stdout exceeded")),
        (1, Some(1), Some("container output exceeds limit")),
    ];
    let engine = FakeEngine::start(cases.len());
    for (data, excess, failure) in cases {
        let broker = LinuxBroker::new(
            engine.authority.clone(),
            ContainerRuntime::Docker,
            "/opt/fixture/docker".into(),
            Arc::new(RecordPort { data, excess }),
        )
        .unwrap();
        adapter = adapter.with_linux_broker(Arc::new(broker));
        let outcome = adapter.execute_stdio_monitored(&payload(""), &ctx()).await;
        match failure {
            None => assert_eq!(
                outcome.unwrap().output["data"].as_str().map(str::len),
                Some(data)
            ),
            Some(message) => {
                let error = outcome.err().unwrap();
                assert!(error.0.contains(message), "{data}: {}", error.0);
            }
        }
        assert!(!adapter.config.lifecycle.is_fenced());
    }
    engine.finish();
}

#[test]
fn dispatch_uses_explicit_broker_and_selected_target() {
    run_quarantine_test_in_child("native::tests::broker_tests::dispatch_checks_broker_in_child");
}

#[tokio::test]
#[ignore = "parent dispatch_uses_explicit_broker_and_selected_target runs this in a child with --ignored"]
async fn dispatch_checks_broker_in_child() {
    let f = Fixture::new();
    let (config, inventory) = binding_tests::setup(&f);
    let adapter = bind_native_node(
        &json!({"nodeType":"container","container":{"command":["/bin/cat"]}}),
        config,
        &DefaultContainerOverrides::default(),
        &inventory,
    )
    .unwrap();
    assert!(
        adapter
            .execute_monitored(&payload(""), &ctx())
            .await
            .is_err()
    );
    assert!(!adapter.config.lifecycle.is_fenced());

    let engine = FakeEngine::start(2);
    let authority = engine.authority.clone();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let broker = LinuxBroker::new(
        authority.clone(),
        ContainerRuntime::Docker,
        "/opt/fixture/docker".into(),
        Arc::new(Port(seen.clone(), ShutdownProof::ConfirmedStopped)),
    )
    .unwrap();
    let mismatch = LinuxBroker::new(
        authority.clone(),
        ContainerRuntime::Podman,
        "/opt/fixture/docker".into(),
        Arc::new(Port(seen.clone(), ShutdownProof::ConfirmedStopped)),
    )
    .unwrap();
    let adapter = adapter.with_linux_broker(Arc::new(mismatch));
    assert!(
        adapter
            .execute_monitored(&payload(""), &ctx())
            .await
            .is_err()
    );
    assert!(seen.lock().unwrap().is_empty());
    assert!(!adapter.config.lifecycle.is_fenced());
    let adapter = adapter.with_linux_broker(Arc::new(broker));
    assert!(
        adapter
            .execute_monitored(&payload(""), &ctx())
            .await
            .is_ok()
    );
    assert_eq!(*seen.lock().unwrap(), ["fixture:one"]);
    assert!(!adapter.config.lifecycle.is_fenced());
    let f2 = Fixture::new();
    let (config, inventory) = binding_tests::setup(&f2);
    let env = DefaultContainerOverrides {
        profile: Some("two".into()),
        ..Default::default()
    };
    let concrete = bind_native_node(
        &json!({"nodeType":"container","container":{"profile":"one","command":["/bin/cat"]}}),
        config,
        &env,
        &inventory,
    )
    .unwrap();
    let uncertain = LinuxBroker::new(
        authority,
        ContainerRuntime::Docker,
        "/opt/fixture/docker".into(),
        Arc::new(Port(seen.clone(), ShutdownProof::Unverified)),
    )
    .unwrap();
    let concrete = concrete.with_linux_broker(Arc::new(uncertain));
    assert!(
        concrete
            .execute_monitored(&payload(""), &ctx())
            .await
            .is_err()
    );
    assert_eq!(*seen.lock().unwrap(), ["fixture:one", "fixture:one"]);
    assert!(concrete.config.lifecycle.is_fenced());
    assert!(
        concrete
            .execute_monitored(&payload(""), &ctx())
            .await
            .is_err()
    );
    engine.finish();
}
