#![forbid(unsafe_code)]

use super::*;
use crate::native::{NativeHostConfig, NativeLifecycle};
use noko_procrun::SystemProcessRunner;
use noko_redact::Redactor;
use noko_sandbox::{
    ContainerInventory, DefaultContainerOverrides, NetworkPolicy, SandboxBackend,
    SandboxIpcProfile, mount_broker::EngineGeneration,
};
use std::collections::HashMap;
use std::{
    io::Read,
    os::unix::{
        fs::{MetadataExt, PermissionsExt},
        net::UnixListener,
    },
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};

static NEXT: AtomicUsize = AtomicUsize::new(0);

struct CountingPort(Arc<AtomicUsize>);
impl LinuxBrokerPort for CountingPort {
    fn execute<'a>(
        &'a self,
        _: LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = LinuxBrokerReport> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            LinuxBrokerReport {
                result: Ok(RunResult::default()),
                shutdown: ShutdownProof::ConfirmedStopped,
            }
        })
    }
}

async fn withheld(mode: u8) {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("target")
        .join(format!(
            "bp-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    let socket = dir.join("engine.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600)).unwrap();
    let uid = std::fs::metadata(&socket).unwrap().uid();
    let config = Arc::new(
        HostEngineConfig::new(
            socket,
            uid,
            uid,
            EngineGeneration::new("synthetic").unwrap(),
        )
        .unwrap(),
    );
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let thread = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mut header = Vec::new();
        while !header.ends_with(b"\r\n\r\n") {
            let mut byte = [0];
            stream.read_exact(&mut byte).unwrap();
            header.push(byte[0]);
            assert!(header.len() < 4096);
        }
        assert!(header.starts_with(b"GET /version "));
        started_tx.send(()).unwrap();
        let mut byte = [0];
        assert_eq!(stream.read(&mut byte).unwrap(), 0);
    });
    let cancel = CancellationToken::new();
    let token = cancel.clone();
    let dispatches = Arc::new(AtomicUsize::new(0));
    let port = Arc::new(CountingPort(dispatches.clone()));
    let broker = LinuxBroker::new(
        config,
        ContainerRuntime::Docker,
        "/opt/fixture/docker".into(),
        port,
    )
    .unwrap();
    let host = HostPaths {
        app_root: dir.join("app"),
        owner_home: dir.join("owner"),
        state_dir: dir.join("state"),
    };
    let work = dir.join("work");
    for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
        std::fs::create_dir(path).unwrap();
    }
    std::fs::set_permissions(&host.app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let registry = host.app_root.join("containers.toml");
    std::fs::write(&registry, "default='one'\n[profiles.one]\nruntime='docker'\nimage='fixture:one'\nrunnerPath='/opt/fixture/docker'\n").unwrap();
    std::fs::set_permissions(registry, std::fs::Permissions::from_mode(0o600)).unwrap();
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work,
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::new(),
    };
    let native = NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/cat")),
        policy,
        host,
        container: None,
        container_limits: ContainerLimits::default(),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &dir.join("pool"),
                1,
                Duration::from_secs(2),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        timeout: Duration::from_secs(5),
        runner: Arc::new(SystemProcessRunner),
        redactor: Redactor::new(),
        progress_event: Arc::new(|| noko_runner::dispatch::ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: serde_json::Value::Null,
            observed_at: std::time::SystemTime::now().into(),
        }),
        lifecycle: Arc::new(NativeLifecycle::default()),
    };
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            "/opt/fixture/docker".into(),
            ["fixture:one".into()],
        )
        .unwrap();
    let adapter = crate::bind_native_node(
        &serde_json::json!({"nodeType":"container","container":{"command":["/bin/cat"]}}),
        native,
        &DefaultContainerOverrides::default(),
        &inventory,
    )
    .unwrap()
    .with_linux_broker(Arc::new(broker));
    let target = adapter.config.container.clone().unwrap();
    let mut command = CommandSpec::new("/bin/cat");
    command.deadline = Some(
        chrono::Utc::now()
            + if mode == 0 {
                chrono::Duration::milliseconds(300)
            } else {
                chrono::Duration::seconds(5)
            },
    );
    let task = tokio::spawn(async move {
        adapter
            .run_linux_broker(
                &target,
                &adapter.config.policy,
                &adapter.config.host,
                command,
                token,
                Duration::from_secs(1),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), started_rx)
        .await
        .unwrap()
        .unwrap();
    match mode {
        1 => cancel.cancel(),
        2 => task.abort(),
        _ => {}
    }
    let result = tokio::time::timeout(Duration::from_secs(2), task)
        .await
        .unwrap();
    if mode == 2 {
        assert!(result.unwrap_err().is_cancelled());
    } else {
        assert!(result.unwrap().is_err());
    }
    thread.join().unwrap();
    assert_eq!(dispatches.load(Ordering::SeqCst), 0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn withheld_version_deadline_prevents_dispatch() {
    withheld(0).await;
}
#[tokio::test]
async fn withheld_version_cancellation_prevents_dispatch() {
    withheld(1).await;
}
#[tokio::test]
async fn abandoned_preflight_closes_connection() {
    withheld(2).await;
}
