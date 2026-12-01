use super::*;
use crate::{
    LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport, bind_native_node,
};
use noko_sandbox::{
    ContainerRuntime, EnvMap,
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
        &EnvMap::new(),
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

    let dir = std::env::current_dir()
        .unwrap()
        .join(format!("d22-port-fixture-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let socket = dir.join("engine.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
    let thread = std::thread::spawn(move || {
        for _ in 0..2 {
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
            let body =
                r#"{"ApiVersion":"1.41","MinAPIVersion":"1.41","Components":[{"Name":"Engine"}]}"#;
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
        HostEngineConfig::new(socket, uid, uid, EngineGeneration::new("fixture").unwrap()).unwrap(),
    );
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
    let env = EnvMap::from([("NOKO_DEFAULT_CONTAINER_PROFILE".into(), "two".into())]);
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
    thread.join().unwrap();
    fs::remove_dir_all(dir).unwrap();
}
