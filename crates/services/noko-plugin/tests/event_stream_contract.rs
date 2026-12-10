#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    net::TcpListener,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};

use noko_plugin::{
    auth::HttpBearerDispatch,
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::{
        EventGrantRequest, EventPluginHost, EventStreamOptions, EventStreamRequest,
        PluginLaunchError, PluginLaunchHost, PluginLaunchOptions, PluginLauncher, StreamEnd,
    },
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId},
    registry::{ManifestDigest, PluginStore},
};
use noko_sandbox::NetworkPolicy;
use semver::Version;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

const SCRIPT: &str = r##"#!/bin/bash
set -eu
[ "$NOKO_PLUGIN_EVENT_JSON" = '{"event_name":"source.stream","payload":{"test":1}}' ]
printf started > "$NOKO_PLUGIN_STATE_DIR/started"
printf '%s' "$NOKO_PLUGIN_AUTH_TOKEN" > "$NOKO_PLUGIN_STATE_DIR/lease.tmp"
mv "$NOKO_PLUGIN_STATE_DIR/lease.tmp" "$NOKO_PLUGIN_STATE_DIR/lease"
case "${1:-relay}" in
  relay)
    printf attempted > "$NOKO_PLUGIN_STATE_DIR/connect-attempt"
    exec 3<>"/dev/tcp/127.0.0.1/$UPSTREAM_PORT"
    while IFS= read -r line <&3; do printf '%s\n' "$line"; done ;;
  exit4) exit 4 ;;
  sleep) exec /bin/sleep 30 ;;
  invalid) printf 'not-json\n' ;;
  bearer) printf '"%s"\n' "$NOKO_PLUGIN_AUTH_TOKEN" ;;
esac
"##;

fn platform() -> Platform {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        Platform::DarwinArm64
    }
    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    {
        Platform::DarwinX64
    }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    {
        Platform::LinuxArm64
    }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    {
        Platform::LinuxX64
    }
}

fn manifest(network: &str, timeout: u64) -> String {
    format!(
        "id='fixture'\nname='Stream fixture'\nversion='1.0.0'\n[[events]]\nname='relay'\non=['source.stream']\nexecutable='bin/run'\nmode='stream'\nnetwork='{network}'\nenv=['UPSTREAM_PORT','SECRET_X']\ntimeout_seconds={timeout}\n[[events]]\nname='oneshot'\non=['session.completed']\nexecutable='bin/run'\nnetwork='none'\n"
    )
}

struct Fixture {
    _temp: tempfile::TempDir,
    _socket: UnixListener,
    state: PathBuf,
    store: PluginStore,
    admission: PluginAdmission,
    host: PluginLaunchHost,
    registry: PluginInvocationRegistry,
    plugin: PluginId,
}

impl Fixture {
    fn new(network: &str, timeout: u64) -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let base = temp.path().canonicalize().unwrap();
        let app = base.join("app");
        let owner_home = base.join("owner");
        let builds = base.join("builds");
        let source = base.join("source");
        fs::create_dir_all(app.join("plugin")).unwrap();
        fs::create_dir(&owner_home).unwrap();
        fs::create_dir(&builds).unwrap();
        fs::set_permissions(&builds, fs::Permissions::from_mode(0o700)).unwrap();
        fs::create_dir_all(source.join("bin")).unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(source.join("bin"), fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(source.join(MANIFEST_FILE), manifest(network, timeout)).unwrap();
        fs::set_permissions(
            source.join(MANIFEST_FILE),
            fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        let executable = source.join("bin/run");
        fs::write(&executable, SCRIPT).unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
        let socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
        let worker = base.join("noko");
        fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
        let host = PluginLaunchHost {
            app_root: app,
            owner_home,
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: Some(builds),
            build_tools: BTreeMap::new(),
        };
        let store = PluginStore::create(&base.join("private")).unwrap();
        let admission =
            PluginAdmission::new(platform(), Version::parse("1.0.0").unwrap(), None).unwrap();
        let record = PluginLifecycle::new(&store, &admission)
            .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
            .unwrap();
        let plugin = record.id().clone();
        let state = store.paths(&plugin).state;
        Self {
            _temp: temp,
            _socket: socket,
            state,
            store,
            admission,
            host,
            registry: PluginInvocationRegistry::new(),
            plugin,
        }
    }

    fn into_host(
        self,
    ) -> (
        Arc<EventPluginHost>,
        tempfile::TempDir,
        UnixListener,
        PathBuf,
        PluginId,
    ) {
        let host = Arc::new(EventPluginHost::new(
            self.registry,
            vec![self.store],
            self.admission,
            self.host,
            std::sync::Arc::new(|_, _, _| Ok(Box::new(()) as Box<dyn Send>)),
        ));
        (host, self._temp, self._socket, self.state, self.plugin)
    }
}

fn request(
    plugin: PluginId,
    mode: &str,
    network: NetworkPolicy,
    env: Vec<(&str, String)>,
) -> EventStreamRequest {
    EventStreamRequest {
        plugin,
        hook: "relay".into(),
        payload: serde_json::json!({"test": 1}),
        arguments: vec![mode.into()],
        grant: EventGrantRequest {
            network,
            environment: env
                .into_iter()
                .map(|(name, value)| (name.into(), Zeroizing::new(value)))
                .collect(),
        },
        max_run: Duration::from_secs(10),
        max_line_bytes: 4096,
    }
}

async fn run(
    host: Arc<EventPluginHost>,
    request: EventStreamRequest,
) -> Result<noko_plugin::launcher::StreamExit, PluginLaunchError> {
    let (tx, _rx) = mpsc::channel(128);
    host.run_event_stream(request, tx, CancellationToken::new())
        .await
}

#[tokio::test]
async fn denied_event_authorization_does_not_start_or_deliver_a_lease() {
    let fixture = Fixture::new("none", 30);
    let state = fixture.state.clone();
    let plugin = fixture.plugin.clone();
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let observed_calls = calls.clone();
    let host = Arc::new(EventPluginHost::new(
        fixture.registry,
        vec![fixture.store],
        fixture.admission,
        fixture.host,
        Arc::new(move |_, _, _| {
            observed_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Err(PluginLaunchError::GrantDenied)
        }),
    ));
    let result = run(
        host,
        request(plugin, "exit4", NetworkPolicy::Denied, vec![]),
    )
    .await;
    assert!(matches!(result, Err(PluginLaunchError::GrantDenied)));
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert!(!state.join("started").exists());
    assert!(!state.join("lease").exists());
}

#[tokio::test]
async fn backpressured_relay_preserves_one_hundred_records() {
    let fixture = Fixture::new("egress", 30);
    let (host, _temp, _socket, _state, plugin) = fixture.into_host();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let upstream = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        for i in 0..100 {
            writeln!(stream, "{{\"index\":{i}}}").unwrap();
        }
    });
    let (tx, mut rx) = mpsc::channel(4);
    let launch = tokio::spawn(host.run_event_stream(
        request(
            plugin,
            "relay",
            NetworkPolicy::EgressAllowed,
            vec![("UPSTREAM_PORT", port.to_string())],
        ),
        tx,
        CancellationToken::new(),
    ));
    let mut lines = Vec::new();
    while let Some(line) = rx.recv().await {
        lines.push(serde_json::from_slice::<serde_json::Value>(&line).unwrap());
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    let result = launch.await.unwrap().unwrap();
    upstream.join().unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.records, 100);
    assert_eq!(
        lines,
        (0..100)
            .map(|i| serde_json::json!({"index":i}))
            .collect::<Vec<_>>()
    );
}

#[tokio::test]
async fn denied_grants_cannot_start_a_process() {
    let fixture = Fixture::new("none", 30);
    let (host, _temp, _socket, state, plugin) = fixture.into_host();
    assert!(matches!(
        run(
            host.clone(),
            request(
                plugin.clone(),
                "exit4",
                NetworkPolicy::EgressAllowed,
                vec![]
            )
        )
        .await,
        Err(PluginLaunchError::GrantDenied)
    ));
    assert!(!state.join("started").exists());
    assert!(matches!(
        run(
            host.clone(),
            request(
                plugin.clone(),
                "exit4",
                NetworkPolicy::Denied,
                vec![("SECRET_Y", "synthetic".into())]
            )
        )
        .await,
        Err(PluginLaunchError::GrantDenied)
    ));
    assert!(!state.join("started").exists());
    assert!(matches!(
        run(
            host.clone(),
            request(
                plugin.clone(),
                "exit4",
                NetworkPolicy::Denied,
                vec![("SECRET_X", "a".into()), ("SECRET_X", "b".into())]
            )
        )
        .await,
        Err(PluginLaunchError::GrantDenied)
    ));
    assert!(!state.join("started").exists());
}

#[tokio::test]
async fn denied_network_prevents_relay_connection() {
    let fixture = Fixture::new("egress", 30);
    let (host, _temp, _socket, state, plugin) = fixture.into_host();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    let result = run(
        host,
        request(
            plugin,
            "relay",
            NetworkPolicy::Denied,
            vec![("UPSTREAM_PORT", port.to_string())],
        ),
    )
    .await
    .unwrap();
    assert_ne!(result.exit_code, 0);
    assert_eq!(
        fs::read_to_string(state.join("connect-attempt")).unwrap(),
        "attempted"
    );
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}

#[tokio::test]
async fn exit_invalid_json_and_bearer_redaction() {
    let fixture = Fixture::new("egress", 30);
    let (host, _temp, _socket, state, plugin) = fixture.into_host();
    let exit = run(
        host.clone(),
        request(plugin.clone(), "exit4", NetworkPolicy::Denied, vec![]),
    )
    .await
    .unwrap();
    assert_eq!(exit.exit_code, 4);
    let token = Zeroizing::new(fs::read_to_string(state.join("lease")).unwrap());
    assert!(matches!(
        host.registry()
            .dispatch_http_bearer(Some(token.trim()), Instant::now()),
        HttpBearerDispatch::Unauthorized
    ));
    assert!(matches!(
        run(
            host.clone(),
            request(plugin.clone(), "invalid", NetworkPolicy::Denied, vec![])
        )
        .await,
        Err(PluginLaunchError::InvalidInput)
    ));
    let (tx, mut rx) = mpsc::channel(4);
    let result = host
        .run_event_stream(
            request(plugin, "bearer", NetworkPolicy::Denied, vec![]),
            tx,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(rx.recv().await.unwrap(), b"\"[REDACTED]\"");
}

#[tokio::test]
async fn deadline_and_cancellation_revoke_the_lease() {
    let fixture = Fixture::new("egress", 10);
    let (host, _temp, _socket, state, plugin) = fixture.into_host();
    let start = Instant::now();
    let deadline = run(
        host.clone(),
        request(plugin.clone(), "sleep", NetworkPolicy::Denied, vec![]),
    )
    .await
    .unwrap();
    assert!(matches!(deadline.end, StreamEnd::Deadline));
    assert!(start.elapsed() < Duration::from_secs(20));
    let deadline_token = Zeroizing::new(fs::read_to_string(state.join("lease")).unwrap());
    assert!(matches!(
        host.registry()
            .dispatch_http_bearer(Some(deadline_token.trim()), Instant::now()),
        HttpBearerDispatch::Unauthorized
    ));
    let fixture = Fixture::new("egress", 30);
    let (host, _cancel_temp, _cancel_socket, state, plugin) = fixture.into_host();
    let cancel = CancellationToken::new();
    let (tx, _rx) = mpsc::channel(4);
    let launch = tokio::spawn(host.clone().run_event_stream(
        request(plugin, "sleep", NetworkPolicy::Denied, vec![]),
        tx,
        cancel.clone(),
    ));
    let token = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(token) = fs::read_to_string(state.join("lease")) {
                break Zeroizing::new(token);
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(matches!(
        host.registry()
            .dispatch_http_bearer(Some(token.trim()), Instant::now()),
        HttpBearerDispatch::Plugin(_)
    ));
    let start = Instant::now();
    cancel.cancel();
    assert!(matches!(
        launch.await.unwrap(),
        Err(PluginLaunchError::Cancelled)
    ));
    assert!(start.elapsed() < Duration::from_secs(10));
    assert!(matches!(
        host.registry()
            .dispatch_http_bearer(Some(token.trim()), Instant::now()),
        HttpBearerDispatch::Unauthorized
    ));
}

#[tokio::test]
async fn changed_manifest_rejects_pinned_digest() {
    let fixture = Fixture::new("egress", 30);
    // The stored manifest remains valid and admissible; only the caller's digest differs.
    let digest = ManifestDigest::of(b"different manifest");
    PluginLifecycle::new(&fixture.store, &fixture.admission)
        .admit_enabled(&fixture.plugin)
        .unwrap();
    let stores = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &stores,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let options = EventStreamOptions {
        arguments: &[],
        caller_ceiling: ScopeSet::default(),
        request: EventGrantRequest {
            network: NetworkPolicy::Denied,
            environment: vec![],
        },
        max_run: Duration::from_secs(5),
        max_line_bytes: 4096,
        on_line: Arc::new(|_| true),
    };
    assert!(matches!(
        launcher
            .run_event_stream_for_digest(
                &fixture.store,
                &fixture.plugin,
                "relay",
                &serde_json::json!({}),
                digest,
                options,
                CancellationToken::new()
            )
            .await,
        Err(PluginLaunchError::EntryUnavailable)
    ));
}

#[tokio::test]
async fn oneshot_entry_rejects_stream_and_ungranted_network() {
    let fixture = Fixture::new("none", 30);
    let stores = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &stores,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let payload = serde_json::json!({});
    let result = launcher
        .run_event(
            &fixture.store,
            &fixture.plugin,
            "relay",
            &payload,
            PluginLaunchOptions::isolated(Duration::from_secs(5)),
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(PluginLaunchError::EntryUnavailable)));
    let mut options = PluginLaunchOptions::isolated(Duration::from_secs(5));
    options.network = NetworkPolicy::EgressAllowed;
    let result = launcher
        .run_event(
            &fixture.store,
            &fixture.plugin,
            "oneshot",
            &payload,
            options,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(PluginLaunchError::GrantDenied)));
}

#[tokio::test]
async fn panicking_stream_sink_revokes_lease() {
    let fixture = Fixture::new("none", 30);
    let digest = PluginLifecycle::new(&fixture.store, &fixture.admission)
        .admit_enabled(&fixture.plugin)
        .unwrap()
        .manifest_digest();
    let stores = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &stores,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let args = ["bearer".to_owned()];
    let options = EventStreamOptions {
        arguments: &args,
        caller_ceiling: ScopeSet::default(),
        request: EventGrantRequest {
            network: NetworkPolicy::Denied,
            environment: vec![],
        },
        max_run: Duration::from_secs(10),
        max_line_bytes: 4096,
        on_line: Arc::new(|_| panic!("synthetic sink panic")),
    };
    let _result = launcher
        .run_event_stream_for_digest(
            &fixture.store,
            &fixture.plugin,
            "relay",
            &serde_json::json!({"test": 1}),
            digest,
            options,
            CancellationToken::new(),
        )
        .await;
    let token = Zeroizing::new(fs::read_to_string(fixture.state.join("lease")).unwrap());
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(token.trim()), Instant::now()),
        HttpBearerDispatch::Unauthorized
    ));
}
