#![cfg(target_os = "macos")]
use noko_events::{
    DispatchOutcome, EventConfig, EventDispatcher, EventEnvelope, EventRule, EventSourceSpec,
    contract::DispatchFuture, serve::EventServer, sources::registry::SourceDeps,
    validate::validate,
};
use noko_plugin::{
    invocation::PluginInvocationRegistry,
    launcher::{EventPluginHost, PluginLaunchHost},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform},
    registry::PluginStore,
};
use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    net::TcpListener,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Recording(Arc<AtomicUsize>, CancellationToken);
impl EventDispatcher for Recording {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            if self.0.fetch_add(1, Ordering::SeqCst) + 1 == 20 {
                self.1.cancel();
            }
            Ok(DispatchOutcome::Dispatched {
                session_id: "fixture".into(),
            })
        })
    }
}
#[tokio::test]
async fn real_seatbelt_stream_dispatches_twenty_records() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let base = temp.path().canonicalize().unwrap();
    let app = base.join("app");
    let owner = base.join("owner");
    let builds = base.join("builds");
    let source = base.join("source");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    fs::create_dir(&builds).unwrap();
    fs::create_dir_all(source.join("bin")).unwrap();
    for p in [&builds, &source, &source.join("bin")] {
        fs::set_permissions(p, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::write(source.join(MANIFEST_FILE), "id='webhooky'\nname='fixture'\nversion='1.0.0'\n[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/run'\nmode='stream'\nnetwork='egress'\nenv=['WEBHOOKY_BASE_URL']\ntimeout_seconds=30\n").unwrap();
    fs::set_permissions(
        source.join(MANIFEST_FILE),
        fs::Permissions::from_mode(0o600),
    )
    .unwrap();
    fs::write(source.join("bin/run"), "#!/bin/bash\nexec 3<>/dev/tcp/127.0.0.1/$WEBHOOKY_BASE_URL\nwhile IFS= read -r line <&3; do printf '%s\\n' \"$line\"; done\n").unwrap();
    fs::set_permissions(source.join("bin/run"), fs::Permissions::from_mode(0o700)).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let worker = base.join("worker");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let store = PluginStore::create(&base.join("private")).unwrap();
    #[cfg(target_arch = "aarch64")]
    let platform = Platform::DarwinArm64;
    #[cfg(target_arch = "x86_64")]
    let platform = Platform::DarwinX64;
    let admission = PluginAdmission::new(platform, "1.0.0".parse().unwrap(), None).unwrap();
    PluginLifecycle::new(&store, &admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let host = Arc::new(EventPluginHost::new(
        PluginInvocationRegistry::new(),
        vec![store],
        admission,
        PluginLaunchHost {
            app_root: app,
            owner_home: owner,
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: Some(builds),
            build_tools: BTreeMap::new(),
        },
        std::sync::Arc::new(|_, _, _| Ok(Box::new(()) as Box<dyn Send>)),
    ));
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let server = std::thread::spawn(move || {
        let start = std::time::Instant::now();
        loop {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    for i in 0..20 {
                        writeln!(
                            stream,
                            "{{\"t\":{i},\"fetched\":false,\"payload\":{{\"i\":{i}}}}}"
                        )
                        .unwrap();
                    }
                    break;
                }
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        && start.elapsed() < Duration::from_secs(20) =>
                {
                    std::thread::sleep(Duration::from_millis(10))
                }
                Err(e) => panic!("listener: {e}"),
            }
        }
    });
    let (frames, receiver) = tokio::sync::mpsc::channel(1);
    frames
        .send(noko_events::runtime_env::EnvironmentFrame {
            generation: 1,
            values: BTreeMap::from([("WEBHOOKY_BASE_URL".into(), Some(port))]),
        })
        .await
        .unwrap();
    let spec: EventSourceSpec=serde_json::from_value(serde_json::json!({"kind":"webhooky","id":"relay","fetch_uuid":"fixture","env":["WEBHOOKY_BASE_URL"]})).unwrap();
    let config = EventConfig {
        event_root: Some(base.clone()),
        read_only: false,
        sources: vec![spec],
        rules: vec![EventRule {
            id: "rule".into(),
            source: "relay".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        env_names: vec![],
    };
    let cancel = CancellationToken::new();
    let count = Arc::new(AtomicUsize::new(0));
    let mut supervisor = noko_app_core::supervisor::Supervisor::new(
        base.join("logs"),
        noko_redact::Redactor::default(),
    )
    .unwrap();
    let deps = SourceDeps {
        event_root: base,
        receipts: None,
        read_only: false,
        event_plugins: Some(host),
    };
    tokio::time::timeout(
        Duration::from_secs(25),
        EventServer::run_with_environment(
            validate(config).unwrap(),
            Arc::new(Recording(count.clone(), cancel.clone())),
            &mut supervisor,
            cancel.clone(),
            deps,
            receiver,
        ),
    )
    .await
    .unwrap()
    .unwrap();
    supervisor.shutdown(Duration::from_secs(2)).await;
    server.join().unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 20);
}
