use super::*;

use std::{fs, path::PathBuf};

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
        let working_dir = base.join("installed");
        for path in [
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
            &working_dir,
        ] {
            fs::create_dir(path).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
            }
        }
        let policy = SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::PluginIpc,
            network: NetworkPolicy::Denied,
            working_dir,
            read_paths: vec![],
            write_paths: vec![],
            credential_paths: vec![],
            environment: Default::default(),
        };
        Self {
            _temp: temp,
            host,
            policy,
        }
    }

    #[cfg(unix)]
    fn socket(&self) -> (PathBuf, std::os::unix::net::UnixListener) {
        let socket = self.host.app_root.join("plugin/plugin-api.sock");
        fs::create_dir(socket.parent().unwrap()).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        (socket, listener)
    }
}

#[cfg(unix)]
#[test]
fn read_only_plugin_cwd_rejects_overlapping_mounts() {
    let mut fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let admitted =
        validate_with_working_access(&fixture.policy, &fixture.host, PluginRootAccess::ReadOnly)
            .unwrap();
    assert!(admitted.read_paths().contains(&fixture.policy.working_dir));
    assert!(!admitted.write_paths().contains(&fixture.policy.working_dir));
    let sub = fixture.policy.working_dir.join("child");
    fs::create_dir(&sub).unwrap();
    for path in [&fixture.policy.working_dir, &sub] {
        fixture.policy.write_paths = vec![path.clone()];
        assert!(
            validate_with_working_access(
                &fixture.policy,
                &fixture.host,
                PluginRootAccess::ReadOnly
            )
            .is_err()
        );
    }
}

#[test]
fn plugin_environment_is_finite_and_preserves_the_sandbox_socket() {
    let bearer = format!("noko_plg_{}", "a".repeat(43));
    let command = || {
        let mut spec = CommandSpec::new("/usr/bin/true");
        spec.env
            .push(("NOKO_SOCKET_PATH".into(), "/fixture/plugin.sock".into()));
        spec
    };
    for key in ["NOKO_SOCKET_PATH", "HOME", "PATH", TOKEN, "NOKO_API_URL"] {
        let mut command = command();
        assert!(
            inject_environment(
                &mut command,
                vec![(key.into(), "fixture".into())],
                &bearer,
                false
            )
            .is_err()
        );
        assert_eq!(command.env.len(), 1);
    }
    let mut command = command();
    assert!(
        inject_environment(
            &mut command,
            vec![
                ("NOKO_PLUGIN_ID".into(), "fixture".into()),
                ("NOKO_PLUGIN_ID".into(), "other".into())
            ],
            &bearer,
            false
        )
        .is_err()
    );
    assert!(inject_environment(&mut command, vec![], "invalid", false).is_err());
    inject_environment(
        &mut command,
        vec![("NOKO_PLUGIN_ID".into(), "fixture".into())],
        &bearer,
        false,
    )
    .unwrap();
    assert!(
        command
            .env
            .iter()
            .any(|(key, value)| key == TOKEN && value == &bearer)
    );
    assert!(!command.args.iter().any(|value| value.contains(&bearer)));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_plugin_preparation_separates_read_only_and_staged_write() {
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let runner = noko_procrun::SystemProcessRunner;
    let executable = Path::new("/usr/bin/touch");
    let identity = path_info(executable).unwrap().identity;
    let bearer = format!("noko_plg_{}", "a".repeat(43));
    for (access, should_write) in [
        (PluginRootAccess::ReadOnly, false),
        (PluginRootAccess::Writable, true),
    ] {
        let mut command = CommandSpec::new(executable);
        command.args.push("fixture-output".into());
        let prepared = prepare_plugin_launch(
            &fixture.policy,
            &fixture.host,
            command,
            access,
            identity,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(prepared.command.path, Path::new("/usr/bin/sandbox-exec"));
        assert!(!prepared.command.env.iter().any(|(key, _)| key == TOKEN));
        let result = prepared
            .run_with_plugin_environment(vec![], &bearer, &runner, CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(result.exit_code == 0, should_write);
        assert_eq!(
            fixture.policy.working_dir.join("fixture-output").is_file(),
            should_write
        );
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn replaced_executable_cannot_receive_a_bearer() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let path = fixture.policy.working_dir.join("engine");
    fs::copy("/usr/bin/true", &path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let runner = noko_procrun::SystemProcessRunner;
    let prepared = prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new(&path),
        PluginRootAccess::ReadOnly,
        path_info(&path).unwrap().identity,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    fs::rename(&path, path.with_extension("original")).unwrap();
    fs::copy("/usr/bin/true", &path).unwrap();
    let result = prepared
        .run_with_plugin_environment(
            vec![],
            &format!("noko_plg_{}", "a".repeat(43)),
            &runner,
            CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(ProcrunError::InvalidCommand(_))));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn failed_confinement_probe_never_exposes_environment_or_prepared_launch() {
    use std::{
        future::Future,
        pin::Pin,
        sync::atomic::{AtomicUsize, Ordering},
    };

    struct RefusingRunner(AtomicUsize);

    impl ProcessRunner for RefusingRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            self.0.fetch_add(1, Ordering::SeqCst);
            assert_eq!(spec.path, Path::new("/usr/bin/sandbox-exec"));
            assert_eq!(spec.args.last().map(String::as_str), Some("/usr/bin/true"));
            assert!(spec.env.is_empty());
            assert!(!spec.inherit_env);
            assert!(spec.stdin.is_none());
            Box::pin(async {
                Ok(RunResult {
                    exit_code: 2,
                    ..RunResult::default()
                })
            })
        }
    }

    let mut fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    fixture
        .policy
        .environment
        .insert("INVENTED_POLICY_VALUE".into(), "synthetic".into());
    let runner = RefusingRunner(AtomicUsize::new(0));
    let command = CommandSpec::new("/usr/bin/touch");
    let identity = path_info(&command.path).unwrap().identity;
    let result = prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        command,
        PluginRootAccess::ReadOnly,
        identity,
        &runner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        result,
        Err(SandboxError::PolicyBlocked(
            "token-free plugin confinement probe failed"
        ))
    ));
    assert_eq!(runner.0.load(Ordering::SeqCst), 1);
}
