#![cfg(target_os = "macos")]

use std::{
    cell::Cell,
    collections::BTreeMap,
    fs,
    future::Future,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::{Path, PathBuf},
    pin::Pin,
    time::Duration,
};

use noko_plugin::{
    auth::HttpBearerDispatch,
    invocation::PluginInvocationRegistry,
    launcher::{
        PluginLaunchError, PluginLaunchHost, PluginLaunchOptions, PluginLauncher,
        PluginProcessOutput,
    },
    lifecycle::{
        BuildHookFailure, ConfinedBuildRunner, InstallOptions, PluginAdmission, PluginLifecycle,
        StagedPluginBuild,
    },
    manifest::{BuildHook, MANIFEST_FILE, Platform, PluginId},
    registry::PluginStore,
};
use semver::Version;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

const RUNTIME: &str = r#"
id = "fixture"
name = "Fictional launcher test"
version = "1.0.0"

[[actions]]
name = "run"
executable = "bin/run"
args = ["action"]
workflow_ids = ["noko/fixture-launch"]

[[events]]
name = "completed"
on = ["session.completed"]
executable = "bin/run"
args = ["event"]

[[startup]]
name = "relay"
executable = "bin/run"
args = ["startup"]
"#;

const SCRIPT: &str = r#"#!/bin/sh
set -eu
[ "$NOKO_PLUGIN_ID" = fixture ]
[ "$PWD" = "$NOKO_PLUGIN_ROOT" ]
[ ! -e "$NOKO_PLUGIN_ROOT/unwritable" ]
[ -z "${CARGO_HOME+x}" ]
[ -z "${NOKO_API_URL+x}" ]
[ -S "$NOKO_SOCKET_PATH" ]
case "$NOKO_PLUGIN_AUTH_TOKEN" in
  noko_plg_*) ;;
  *) exit 71 ;;
esac
if ( : > "$NOKO_PLUGIN_ROOT/unwritable" ) 2>/dev/null; then
  exit 72
fi
case "$1" in
  event) [ "$NOKO_PLUGIN_EVENT_JSON" = '{"fixture":"invented"}' ] ;;
  *) [ -z "${NOKO_PLUGIN_EVENT_JSON+x}" ] ;;
esac
printf '%s\n' "$1"
printf '%s\n' "$NOKO_PLUGIN_AUTH_TOKEN"
"#;

const WAIT_SCRIPT: &str = r#"#!/bin/sh
set -eu
umask 077
printf '%s\n' "$NOKO_PLUGIN_AUTH_TOKEN" > "$NOKO_PLUGIN_STATE_DIR/lease"
printf '%s\n' "$$" > "$NOKO_PLUGIN_STATE_DIR/pid"
while :; do /bin/sleep 1; done
"#;

const BUILD: &str = r#"
id = "built"
name = "Fictional build test"
version = "1.0.0"

[[build]]
command = "bin/build"

[[actions]]
name = "run"
executable = "bin/new-program"
workflow_ids = ["noko/fixture-build"]
"#;

const BUILD_SCRIPT: &str = r#"#!/bin/sh
set -eu
[ "$NOKO_PLUGIN_ID" = built ]
[ "$PWD" = "$NOKO_PLUGIN_ROOT" ]
printf 'generated fixture\n' > bin/new-program
/bin/chmod 700 bin/new-program
printf 'scratch fixture\n' > "$NOKO_PLUGIN_STATE_DIR/isolation"
"#;

fn write_program(path: &Path, source: &str) {
    fs::write(path, source).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

struct Fixture {
    _temp: tempfile::TempDir,
    _socket: UnixListener,
    base: PathBuf,
    store: PluginStore,
    admission: PluginAdmission,
    host: PluginLaunchHost,
    registry: PluginInvocationRegistry,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let base = temp.path().canonicalize().unwrap();
        let app = base.join("app");
        let owner_home = base.join("owner");
        let builds = base.join("builds");
        fs::create_dir_all(app.join("plugin")).unwrap();
        fs::create_dir(&owner_home).unwrap();
        fs::create_dir(&builds).unwrap();
        fs::set_permissions(&builds, fs::Permissions::from_mode(0o700)).unwrap();
        let socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
        let worker = base.join("noko");
        write_program(&worker, "#!/bin/sh\nexit 0\n");
        let host = PluginLaunchHost {
            app_root: app,
            owner_home,
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: Some(builds),
            build_tools: BTreeMap::new(),
        };
        let store = PluginStore::create(&base.join("private")).unwrap();
        let admission = PluginAdmission::new(
            Platform::DarwinArm64,
            Version::parse("1.0.0").unwrap(),
            None,
        )
        .unwrap();
        Self {
            _temp: temp,
            _socket: socket,
            base,
            store,
            admission,
            host,
            registry: PluginInvocationRegistry::new(),
        }
    }

    fn source(&self, manifest: &str, file: &str, script: &str) -> PathBuf {
        let root = self.base.join("source");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::write(root.join(MANIFEST_FILE), manifest).unwrap();
        write_program(&root.join("bin").join(file), script);
        root
    }
}

#[tokio::test]
async fn ipc_action_accepts_explicit_seatbelt_sandbox() {
    let fixture = Fixture::new();
    let manifest = RUNTIME.replace(
        "args = [\"action\"]",
        "args = [\"action\"]\nsandbox = \"seatbelt\"",
    );
    let source = fixture.source(&manifest, "run", SCRIPT);
    PluginLifecycle::new(&fixture.store, &fixture.admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let output = launcher
        .run_action(
            "noko/fixture-launch",
            PluginLaunchOptions::isolated(Duration::from_secs(5)),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(output.exit_code, 0);
    assert!(output.stdout.starts_with(b"action\n"));
}

#[tokio::test]
async fn actual_seatbelt_launches_readonly_actions_events_and_startups_and_redacts() {
    let fixture = Fixture::new();
    let source = fixture.source(RUNTIME, "run", SCRIPT);
    let lifecycle = PluginLifecycle::new(&fixture.store, &fixture.admission);
    let record = lifecycle
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let limits = || PluginLaunchOptions::isolated(Duration::from_secs(5));
    let outputs = [
        (
            "action",
            launcher
                .run_action("noko/fixture-launch", limits(), CancellationToken::new())
                .await,
        ),
        (
            "event",
            launcher
                .run_event(
                    &fixture.store,
                    record.id(),
                    "completed",
                    &serde_json::json!({"fixture":"invented"}),
                    limits(),
                    CancellationToken::new(),
                )
                .await,
        ),
        (
            "startup",
            launcher
                .run_startup(
                    &fixture.store,
                    record.id(),
                    "relay",
                    limits(),
                    CancellationToken::new(),
                )
                .await,
        ),
    ];
    for (kind, output) in outputs {
        let output = output.unwrap();
        assert_eq!(output.exit_code, 0, "{kind}");
        assert!(!output.signaled);
        assert!(
            output.stdout == format!("{kind}\n[REDACTED]\n").as_bytes(),
            "{kind} output did not match the expected redacted form"
        );
    }
    assert!(!source.join("unwritable").exists());
}

#[tokio::test]
async fn pre_cancelled_or_oversized_requests_and_disabled_plugins_fail_closed() {
    let fixture = Fixture::new();
    let source = fixture.source(RUNTIME, "run", SCRIPT);
    let lifecycle = PluginLifecycle::new(&fixture.store, &fixture.admission);
    let record = lifecycle
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let cancelled = CancellationToken::new();
    cancelled.cancel();
    let limits = || PluginLaunchOptions::isolated(Duration::from_secs(5));
    assert!(matches!(
        launcher
            .run_action("noko/fixture-launch", limits(), cancelled)
            .await,
        Err(PluginLaunchError::Cancelled)
    ));
    let args = vec!["x".repeat(64 * 1024)];
    let mut oversized = limits();
    oversized.arguments = &args;
    assert!(matches!(
        launcher
            .run_action("noko/fixture-launch", oversized, CancellationToken::new())
            .await,
        Err(PluginLaunchError::InvalidInput)
    ));
    let mut writable = limits();
    writable.workflow_paths.artifact_dir = Some(source.clone());
    assert!(matches!(
        launcher
            .run_action("noko/fixture-launch", writable, CancellationToken::new())
            .await,
        Err(PluginLaunchError::SandboxPreparation(
            noko_sandbox::SandboxError::PolicyBlocked(_)
        ))
    ));
    assert!(!source.join("unwritable").exists());
    lifecycle.disable(record.id(), record.updated_at()).unwrap();
    assert!(matches!(
        launcher
            .run_action("noko/fixture-launch", limits(), CancellationToken::new())
            .await,
        Err(PluginLaunchError::EntryUnavailable)
    ));
}

#[tokio::test]
async fn real_seatbelt_startup_cancels_and_revokes_an_active_credential() {
    let fixture = Fixture::new();
    let source = fixture.source(RUNTIME, "run", WAIT_SCRIPT);
    let lifecycle = PluginLifecycle::new(&fixture.store, &fixture.admission);
    let record = lifecycle
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let state = fixture.store.paths(record.id()).state;
    let cancel = CancellationToken::new();
    let start = launcher.run_startup(
        &fixture.store,
        record.id(),
        "relay",
        PluginLaunchOptions::isolated(Duration::from_secs(10)),
        cancel.clone(),
    );
    tokio::pin!(start);
    let (credential, pid) = wait_for_child(&state, start.as_mut()).await;
    assert!(process_is_alive(&pid));
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Plugin(_)
    ));
    cancel.cancel();
    let result = start.await;
    assert!(matches!(result, Err(PluginLaunchError::Cancelled)));
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Unauthorized
    ));
    assert!(!process_is_alive(&pid));
    fs::remove_file(state.join("lease")).unwrap();
}

async fn wait_for_child(
    state: &Path,
    launch: Pin<&mut impl Future<Output = Result<PluginProcessOutput, PluginLaunchError>>>,
) -> (Zeroizing<String>, String) {
    let ready = async {
        loop {
            if let (Ok(token), Ok(pid)) = (
                fs::read_to_string(state.join("lease")).map(Zeroizing::new),
                fs::read_to_string(state.join("pid")),
            ) && token.trim().len() == 52
                && pid.trim().parse::<u32>().is_ok()
            {
                break (token, pid.trim().to_owned());
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
    };
    tokio::select! {
        biased;
        result = tokio::time::timeout(Duration::from_secs(5), ready) => {
            result.unwrap_or_else(|_| panic!(
                "startup remained pending without readiness (pid: {}, lease: {})",
                state.join("pid").exists(), state.join("lease").exists()
            ))
        }
        result = launch => match result {
            Ok(output) => panic!(
                "startup exited before readiness (exit: {}, signalled: {}, truncated: {})",
                output.exit_code, output.signaled, output.truncated
            ),
            Err(error) => panic!(
                "startup failed before readiness: {error:?} (pid: {}, lease: {})",
                state.join("pid").exists(), state.join("lease").exists()
            ),
        },
    }
}

#[tokio::test]
async fn dropped_startup_future_revokes_and_reaps_the_real_child() {
    let fixture = Fixture::new();
    let source = fixture.source(RUNTIME, "run", WAIT_SCRIPT);
    let record = PluginLifecycle::new(&fixture.store, &fixture.admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let state = fixture.store.paths(record.id()).state;
    let mut child = Box::pin(launcher.run_startup(
        &fixture.store,
        record.id(),
        "relay",
        PluginLaunchOptions::isolated(Duration::from_secs(15)),
        CancellationToken::new(),
    ));
    let (credential, pid) = wait_for_child(&state, child.as_mut()).await;
    assert!(process_is_alive(&pid));
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Plugin(_)
    ));
    drop(child);
    tokio::time::timeout(Duration::from_secs(3), async {
        while process_is_alive(&pid) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Unauthorized
    ));
    fs::remove_file(state.join("lease")).unwrap();
}

#[tokio::test]
async fn deadline_kills_the_real_startup_and_revokes_its_token() {
    let fixture = Fixture::new();
    let source = fixture.source(RUNTIME, "run", WAIT_SCRIPT);
    let record = PluginLifecycle::new(&fixture.store, &fixture.admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let state = fixture.store.paths(record.id()).state;
    let child = launcher.run_startup(
        &fixture.store,
        record.id(),
        "relay",
        // This deadline covers actual Seatbelt preparation as well as the child.
        PluginLaunchOptions::isolated(Duration::from_secs(6)),
        CancellationToken::new(),
    );
    tokio::pin!(child);
    let (credential, pid) = wait_for_child(&state, child.as_mut()).await;
    assert!(process_is_alive(&pid));
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Plugin(_)
    ));
    let result = child.await;
    assert!(matches!(result, Err(PluginLaunchError::Timeout)));
    assert!(!process_is_alive(&pid));
    assert!(matches!(
        fixture
            .registry
            .dispatch_http_bearer(Some(credential.trim()), Instant::now().into_std()),
        HttpBearerDispatch::Unauthorized
    ));
    fs::remove_file(state.join("lease")).unwrap();
}

fn process_is_alive(pid: &str) -> bool {
    assert!(pid.parse::<u32>().is_ok_and(|pid| pid > 1));
    std::process::Command::new("/bin/kill")
        .args(["-0", pid])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap()
        .success()
}

struct DiagnosticBuildRunner<'a> {
    launcher: &'a PluginLauncher<'a>,
    runtime: tokio::runtime::Handle,
    observation: Cell<Option<Result<BuildExit, PluginLaunchError>>>,
}

#[derive(Debug, Clone, Copy)]
struct BuildExit {
    code: i32,
    signaled: bool,
    truncated: bool,
}

impl ConfinedBuildRunner for DiagnosticBuildRunner<'_> {
    fn run_confined(&self, _: &Path, _: &BuildHook) -> Result<(), BuildHookFailure> {
        Err(BuildHookFailure::Failed)
    }

    fn run_staged(&self, stage: StagedPluginBuild<'_>) -> Result<(), BuildHookFailure> {
        let result = self
            .runtime
            .block_on(self.launcher.run_build(
                stage,
                Duration::from_secs(5),
                CancellationToken::new(),
            ))
            .map(|output| BuildExit {
                code: output.exit_code,
                signaled: output.signaled,
                truncated: output.truncated,
            });
        self.observation.set(Some(result));
        match result {
            Ok(BuildExit {
                code: 0,
                signaled: false,
                truncated: false,
            }) => Ok(()),
            _ => Err(BuildHookFailure::Failed),
        }
    }
}

#[tokio::test]
async fn installed_build_uses_writable_staging_and_disposable_private_runtime() {
    let fixture = Fixture::new();
    let source = fixture.source(BUILD, "build", BUILD_SCRIPT);
    let runtime = tokio::runtime::Handle::current();
    tokio::task::spawn_blocking(move || {
        let stores = [&fixture.store];
        let launcher = PluginLauncher::new(
            &fixture.registry,
            &stores,
            &fixture.admission,
            &fixture.host,
            &|_| Ok(Box::new(()) as Box<dyn Send>),
        );
        let supervisor = DiagnosticBuildRunner {
            launcher: &launcher,
            runtime,
            observation: Cell::new(None),
        };
        let lifecycle = PluginLifecycle::new(&fixture.store, &fixture.admission);
        let record = lifecycle
            .install_local(
                &source,
                "2025-01-02T03:04:05Z".parse().unwrap(),
                InstallOptions {
                    no_build: false,
                    build_runner: Some(&supervisor),
                },
            )
            .unwrap_or_else(|error| {
                let build = supervisor.observation.get();
                panic!("fixture install failed: {error:?} (supervised build outcome: {build:?})");
            });
        let id = PluginId::parse("built").unwrap();
        assert_eq!(record.id(), &id);
        assert_eq!(
            fs::read(record.root_path().join("bin/new-program")).unwrap(),
            b"generated fixture\n"
        );
        assert!(!source.join("bin/new-program").exists());
        assert!(!fixture.store.paths(&id).state.join("isolation").exists());
        assert_eq!(
            fs::read_dir(fixture.host.build_runtime_parent.as_ref().unwrap())
                .unwrap()
                .count(),
            0
        );
        lifecycle.uninstall(&id).unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn confined_action_receives_bounded_stdin_and_eof() {
    let fixture = Fixture::new();
    let source = fixture.source(
        RUNTIME,
        "run",
        r#"#!/bin/sh
set -eu
[ "$1" = action ]
printf started > "$NOKO_PLUGIN_STATE_DIR/started"
if [ -e "$NOKO_PLUGIN_STATE_DIR/count-input" ]; then
  exec /usr/bin/wc -c
fi
exec /bin/cat
"#,
    );
    let record = PluginLifecycle::new(&fixture.store, &fixture.admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let scopes = [&fixture.store];
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &scopes,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let state = fixture.store.paths(record.id()).state;
    let limits = || PluginLaunchOptions::isolated(Duration::from_secs(5));
    let input = b"{\"value\":\"fixture\"}\n\0\xff";
    let output = launcher
        .run_action_with_stdin(
            "noko/fixture-launch",
            limits(),
            input,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(output.exit_code, 0);
    assert!(output.stdout == input);
    assert!(state.join("started").exists());
    fs::remove_file(state.join("started")).unwrap();

    let output = launcher
        .run_action("noko/fixture-launch", limits(), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(output.exit_code, 0);
    assert!(output.stdout.is_empty());
    fs::remove_file(state.join("started")).unwrap();

    // Match the X SDK's 8 MiB input limit without filling the output pipe.
    let max_input_bytes = 8 * 1024 * 1024;
    let oversized = vec![0; max_input_bytes + 1];
    fs::write(state.join("count-input"), b"").unwrap();
    let output = launcher
        .run_action_with_stdin(
            "noko/fixture-launch",
            limits(),
            &oversized[..max_input_bytes],
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(output.exit_code, 0);
    assert_eq!(
        std::str::from_utf8(&output.stdout)
            .unwrap()
            .trim()
            .parse::<usize>()
            .unwrap(),
        max_input_bytes
    );
    fs::remove_file(state.join("started")).unwrap();

    assert!(matches!(
        launcher
            .run_action_with_stdin(
                "noko/fixture-launch",
                limits(),
                &oversized,
                CancellationToken::new(),
            )
            .await,
        Err(PluginLaunchError::InvalidInput)
    ));
    assert!(!state.join("started").exists());
}

#[tokio::test]
async fn confined_command_uses_pinned_argv_and_preserves_exit_code() {
    let fixture = Fixture::new();
    let manifest = r#"
id = "fixture"
name = "Fictional command"
version = "1.0.0"
[[commands]]
name = "fixture-cmd"
executable = "bin/run"
args = ["fixed"]
flags = []
"#;
    let script = r#"#!/bin/sh
set -eu
[ "$1" = fixed ]
[ "$2" = caller ]
[ -S "$NOKO_SOCKET_PATH" ]
if ( : > "$NOKO_PLUGIN_ROOT/unwritable" ) 2>/dev/null; then exit 72; fi
printf 'confined command\n'
exit 37
"#;
    let source = fixture.source(manifest, "run", script);
    PluginLifecycle::new(&fixture.store, &fixture.admission)
        .link(&source, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let stores = [&fixture.store];
    let command = noko_plugin::resolution::PluginResolver::new(&stores, &fixture.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(
        &fixture.registry,
        &stores,
        &fixture.admission,
        &fixture.host,
        &|_| Ok(Box::new(()) as Box<dyn Send>),
    );
    let arguments = vec!["caller".to_owned()];
    let mut options = PluginLaunchOptions::isolated(Duration::from_secs(30));
    options.arguments = &arguments;
    let output = launcher
        .run_command(&command, options, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(output.exit_code, 37);
    assert_eq!(output.stdout, b"confined command\n");
}
