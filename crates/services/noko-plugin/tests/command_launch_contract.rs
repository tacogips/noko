#![cfg(target_os = "macos")]

use noko_plugin::{
    invocation::PluginInvocationRegistry,
    launcher::{
        AuthorizedAction, CommandCwdGrant, CommandLaunchOptions, JsonlStreamOptions,
        PluginLaunchError, PluginLaunchHost, PluginLauncher,
    },
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform},
    registry::PluginStore,
    resolution::{PluginResolver, ResolvedWorkflowAction},
};
use semver::Version;
use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    store: PluginStore,
    admission: PluginAdmission,
    host: PluginLaunchHost,
    registry: PluginInvocationRegistry,
}

impl Fixture {
    fn new(extra: &str, script: &str) -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("source");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::write(
            root.join(MANIFEST_FILE),
            format!(
                r#"id = "fixture"
name = "Fixture"
version = "1.0.0"
[[commands]]
name = "fixture-cmd"
executable = "bin/run"
flags = []
{extra}
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/fixture-cli"]
"#
            ),
        )
        .unwrap();
        fs::write(root.join("bin/run"), script).unwrap();
        fs::set_permissions(root.join("bin/run"), fs::Permissions::from_mode(0o700)).unwrap();
        let app_root = base.join("app");
        let owner_home = base.join("owner");
        fs::create_dir(&app_root).unwrap();
        fs::create_dir(&owner_home).unwrap();
        let store = PluginStore::create(&base.join("private")).unwrap();
        let admission = PluginAdmission::new(
            Platform::DarwinArm64,
            Version::parse("1.0.0").unwrap(),
            None,
        )
        .unwrap();
        PluginLifecycle::new(&store, &admission)
            .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
            .unwrap();
        Self {
            _temp: temp,
            root,
            store,
            admission,
            host: PluginLaunchHost {
                app_root,
                owner_home,
                worker_executable: base.join("absent-worker"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            },
            registry: PluginInvocationRegistry::new(),
        }
    }
}
fn options() -> CommandLaunchOptions<'static> {
    CommandLaunchOptions {
        arguments: &[],
        timeout: Duration::from_secs(30),
        stdin: Vec::new(),
        stdin_stream: None,
        output: None,
        cwd: None,
    }
}

#[tokio::test]
async fn writable_cwd_grant_is_denied_before_execution() {
    let f = Fixture::new(
        "",
        "#!/bin/sh\nprintf marker > \"$NOKO_PLUGIN_STATE_DIR/marker\"\n",
    );
    let cwd = f._temp.path().join("cwd");
    fs::create_dir(&cwd).unwrap();
    let cwd = cwd.canonicalize().unwrap();
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let mut opts = options();
    opts.cwd = Some(CommandCwdGrant {
        path: cwd,
        writable: true,
    });
    assert!(matches!(
        launcher
            .run_cli_command(&command, opts, CancellationToken::new())
            .await,
        Err(PluginLaunchError::GrantDenied)
    ));
    assert!(!command.storage_paths().state.join("marker").exists());
}

#[tokio::test]
async fn declared_writable_cwd_grant_allows_writing() {
    let f = Fixture::new(
        "cwd_access = \"write\"",
        "#!/bin/sh\nprintf granted > result\n",
    );
    let cwd = f._temp.path().join("cwd");
    fs::create_dir(&cwd).unwrap();
    let cwd = cwd.canonicalize().unwrap();
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let mut opts = options();
    opts.cwd = Some(CommandCwdGrant {
        path: cwd.clone(),
        writable: true,
    });
    let result = launcher
        .run_cli_command(&command, opts, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0);
    assert_eq!(fs::read(cwd.join("result")).unwrap(), b"granted");
}

#[tokio::test]
async fn read_cwd_grant_sets_working_directory_and_allows_reading() {
    let f = Fixture::new("", "#!/bin/sh\nexec /bin/cat data.txt\n");
    let cwd = f._temp.path().join("cwd");
    fs::create_dir(&cwd).unwrap();
    let cwd = cwd.canonicalize().unwrap();
    fs::write(cwd.join("data.txt"), b"cwd fixture contents\n").unwrap();
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let data = Arc::new(Mutex::new(Vec::new()));
    let captured = data.clone();
    let mut opts = options();
    opts.cwd = Some(CommandCwdGrant {
        path: cwd,
        writable: false,
    });
    opts.output = Some(Arc::new(move |_, bytes| {
        captured.lock().unwrap().extend_from_slice(bytes)
    }));
    let exit = launcher
        .run_cli_command(&command, opts, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(exit.exit_code, 0);
    assert_eq!(*data.lock().unwrap(), b"cwd fixture contents\n");
}

#[tokio::test]
async fn command_streams_stdin_without_ipc_environment_and_preserves_exit() {
    let f = Fixture::new(
        "",
        r#"#!/bin/sh
set -eu
[ -z "${NOKO_PLUGIN_AUTH_TOKEN+x}" ]
[ -z "${NOKO_SOCKET_PATH+x}" ]
[ -z "${NOKO_API_URL+x}" ]
[ -z "${NOKO_BIN_PATH+x}" ]
[ "$NOKO_PLUGIN_ID" = fixture ]
/bin/cat
exit 37
"#,
    );
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let data = Arc::new(Mutex::new(Vec::new()));
    let captured = data.clone();
    let mut opts = options();
    opts.stdin = b"fixture input\n".to_vec();
    opts.output = Some(Arc::new(move |_, bytes| {
        captured.lock().unwrap().extend_from_slice(bytes)
    }));
    let exit = launcher
        .run_cli_command(&command, opts, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(exit.exit_code, 37);
    assert!(!exit.signaled);
    assert_eq!(*data.lock().unwrap(), b"fixture input\n");
}

#[tokio::test]
async fn scoped_commands_are_rejected_before_the_script_runs() {
    let f = Fixture::new(
        "host_scopes = [\"kv:read\"]",
        "#!/bin/sh\nprintf marker > \"$NOKO_PLUGIN_STATE_DIR/marker\"\n",
    );
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    assert!(matches!(
        launcher
            .run_cli_command(&command, options(), CancellationToken::new())
            .await,
        Err(PluginLaunchError::HostScopesRequireIpc)
    ));
    assert!(!command.storage_paths().state.join("marker").exists());
}

#[tokio::test]
async fn command_timeout_and_changed_executable_fail_closed() {
    let f = Fixture::new("timeout_seconds = 1", "#!/bin/sh\nexec /bin/sleep 30\n");
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    assert!(matches!(
        launcher
            .run_cli_command(&command, options(), CancellationToken::new())
            .await,
        Err(PluginLaunchError::Timeout)
    ));
    fs::rename(f.root.join("bin/run"), f.root.join("bin/old")).unwrap();
    fs::write(f.root.join("bin/run"), "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(f.root.join("bin/run"), fs::Permissions::from_mode(0o700)).unwrap();
    assert!(matches!(
        launcher
            .run_cli_command(&command, options(), CancellationToken::new())
            .await,
        Err(PluginLaunchError::EntryUnavailable)
    ));
}

#[tokio::test]
async fn authorized_action_runs_without_ipc() {
    let f = Fixture::new("", "#!/bin/sh\nexit 29\n");
    let stores = [&f.store];
    let ResolvedWorkflowAction::External(action) = PluginResolver::new(&stores, &f.admission)
        .resolve_manifest_action("noko/fixture-cli")
        .unwrap()
    else {
        panic!("expected action")
    };
    let version = action.version();
    let digest = action.manifest_digest();
    let authorized = AuthorizedAction {
        workflow: action.workflow_id(),
        plugin: action.plugin_id(),
        action: action.action_name(),
        version: &version,
        manifest_digest: &digest,
        executable: action.pinned_executable(),
        resolved: &action,
    };
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let exit = launcher
        .run_cli_action(&authorized, options(), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(exit.exit_code, 29);
    assert!(!exit.signaled);
}

#[tokio::test]
async fn jsonl_stream_validates_bounds_framing_and_exit() {
    for (script, line_limit, total_limit, expected) in [
        (
            "#!/bin/sh\nprintf '{\\\"a\\\":1}\\n'\nexit 7\n",
            64,
            64,
            None,
        ),
        (
            "#!/bin/sh\nprintf '12345\\n'\n",
            4,
            64,
            Some(PluginLaunchError::InvalidInput),
        ),
        (
            "#!/bin/sh\nprintf '1\\n2\\n'\n",
            64,
            3,
            Some(PluginLaunchError::InvalidInput),
        ),
        (
            "#!/bin/sh\nprintf 'not-json\\n'\n",
            64,
            64,
            Some(PluginLaunchError::InvalidInput),
        ),
        (
            "#!/bin/sh\nprintf '123'\n",
            64,
            64,
            Some(PluginLaunchError::InvalidInput),
        ),
    ] {
        let f = Fixture::new("", script);
        let stores = [&f.store];
        let command = PluginResolver::new(&stores, &f.admission)
            .resolve_command("fixture-cmd")
            .unwrap();
        let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
            Ok(Box::new(()) as Box<dyn Send>)
        });
        let result = launcher
            .run_cli_command_jsonl(
                &command,
                JsonlStreamOptions {
                    arguments: &[],
                    timeout: Duration::from_secs(30),
                    max_line_bytes: line_limit,
                    max_total_bytes: total_limit,
                    on_line: Arc::new(|_| true),
                },
                CancellationToken::new(),
            )
            .await;
        match expected {
            Some(error) => assert_eq!(result.unwrap_err(), error),
            None => assert_eq!(result.unwrap().exit_code, 7),
        }
    }
}

#[tokio::test]
async fn jsonl_stream_reports_cancellation() {
    let f = Fixture::new("", "#!/bin/sh\nexec /bin/sleep 30\n");
    let stores = [&f.store];
    let command = PluginResolver::new(&stores, &f.admission)
        .resolve_command("fixture-cmd")
        .unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let cancel = CancellationToken::new();
    let child = cancel.clone();
    let future = launcher.run_cli_command_jsonl(
        &command,
        JsonlStreamOptions {
            arguments: &[],
            timeout: Duration::from_secs(30),
            max_line_bytes: 64,
            max_total_bytes: 64,
            on_line: Arc::new(|_| true),
        },
        cancel,
    );
    let (result, ()) = tokio::join!(future, async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        child.cancel();
    });
    assert_eq!(result.unwrap_err(), PluginLaunchError::Cancelled);
}
