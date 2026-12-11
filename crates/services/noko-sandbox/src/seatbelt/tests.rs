#[cfg(unix)]
mod build_hook;

use super::*;
use crate::validate_sandbox_policy;
use std::{
    collections::HashMap,
    fs,
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
};

struct Fixture {
    _directory: tempfile::TempDir,
    base: PathBuf,
    host: HostPaths,
    policy: SandboxPolicy,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir_in("/tmp").unwrap();
        let base = directory.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let work = base.join("work");
        for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
            fs::create_dir(path).unwrap();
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
            environment: HashMap::new(),
        };
        Self {
            _directory: directory,
            base,
            host,
            policy,
        }
    }

    #[cfg(unix)]
    fn plugin_socket(&mut self) -> (PathBuf, std::os::unix::net::UnixListener) {
        let path = self.host.app_root.join("plugin/plugin-api.sock");
        fs::create_dir(path.parent().unwrap()).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        self.policy.ipc = SandboxIpcProfile::PluginIpc;
        (path, listener)
    }

    fn profile(&self) -> String {
        render_seatbelt_profile(&validate_sandbox_policy(&self.policy, &self.host).unwrap())
            .unwrap()
    }

    #[cfg(target_os = "macos")]
    async fn run(&self, executable: &str, args: &[&str]) -> RunResult {
        let mut command = CommandSpec::new(executable);
        command.args = args.iter().map(|arg| (*arg).to_owned()).collect();
        // The raw command environment is intentionally outside policy authority.
        command
            .env
            .push(("UNAPPROVED_TEST_DATA".to_owned(), "invented".to_owned()));
        let runner = noko_procrun::SystemProcessRunner;
        run_seatbelt(
            &self.policy,
            &self.host,
            command,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap()
    }
}

#[test]
fn routes_rules_to_exact_roots_and_safe_literals() {
    let mut fixture = Fixture::new();
    let read = fixture.base.join("read\"quote\\slash");
    let credential = fixture.base.join("fixture-credential");
    fs::create_dir(&read).unwrap();
    fs::write(&credential, b"invented fixture").unwrap();
    fixture.policy.read_paths.push(read.clone());
    fixture.policy.credential_paths.push(credential.clone());
    let profile = fixture.profile();
    assert!(profile.starts_with("(version 1)\n(deny default)\n"));
    assert!(profile.contains("(allow file-read-data (literal \"/\"))"));
    assert!(profile.contains("(allow signal (target same-sandbox))"));
    assert!(profile.contains(&format!(
        "(allow file-read* (subpath {}))",
        literal(&read).unwrap()
    )));
    assert!(profile.contains("read\\\"quote\\\\slash"));
    assert!(profile.contains(&format!(
        "(deny file-write* (subpath {}))",
        literal(&credential).unwrap()
    )));
    assert!(profile.contains(&format!(
        "(deny file* (subpath {}))",
        literal(&fixture.host.app_root.join("operator")).unwrap()
    )));
    assert!(profile.contains(&format!(
        "(deny network-outbound (local unix-socket (subpath {})))",
        literal(&fixture.host.app_root.join("control.sock")).unwrap()
    )));
    assert!(!profile.contains("(allow file-read*)"));
    assert!(!profile.contains("(allow file-write*)"));
    assert!(!profile.contains("(allow network-"));
    assert!(!profile.contains("mach-lookup"));
    assert!(literal(Path::new("/invalid\nfixture")).is_err());
    assert!(literal(Path::new("not-absolute")).is_err());
}

#[test]
fn nested_write_denies_are_rendered_after_write_grants() {
    let mut fixture = Fixture::new();
    let deny = fixture.policy.working_dir.join("config");
    fixture.policy.deny_write_paths.push(deny.clone());
    let profile = fixture.profile();
    let allow = format!(
        "(allow file-write* (subpath {}))",
        literal(&fixture.policy.working_dir).unwrap()
    );
    let deny_rule = format!("(deny file-write* (subpath {}))", literal(&deny).unwrap());
    assert!(profile.find(&deny_rule).unwrap() > profile.find(&allow).unwrap());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_denies_nested_writes_and_allows_sibling() {
    let mut fixture = Fixture::new();
    let root = fixture.policy.working_dir.clone();
    for name in ["config", "config.worktree"] {
        fs::write(root.join(name), b"original").unwrap();
    }
    for name in ["hooks", "info", "objects"] {
        fs::create_dir(root.join(name)).unwrap();
    }
    fixture.policy.deny_write_paths = ["config", "config.worktree", "hooks", "info"]
        .into_iter()
        .map(|name| root.join(name))
        .collect();
    for path in [
        root.join("config"),
        root.join("config.worktree"),
        root.join("hooks/new"),
        root.join("info/new"),
    ] {
        let result = fixture
            .run("/usr/bin/touch", &[path.to_str().unwrap()])
            .await;
        assert_ne!(result.exit_code, 0, "{}", path.display());
    }
    let sibling = root.join("objects/new");
    assert_eq!(
        fixture
            .run("/usr/bin/touch", &[sibling.to_str().unwrap()])
            .await
            .exit_code,
        0
    );
    assert!(sibling.exists());
}

#[cfg(unix)]
#[test]
fn egress_and_plugin_socket_are_independently_granted() {
    let mut fixture = Fixture::new();
    let (socket, _listener) = fixture.plugin_socket();
    let plugin_rule = format!(
        "(allow network-outbound (local unix-socket (literal {})))",
        literal(&socket).unwrap()
    );
    let plugin = fixture.profile();
    assert!(plugin.contains(&plugin_rule));
    assert!(!plugin.contains("(remote ip)"));
    fixture.policy.ipc = SandboxIpcProfile::GeneralCommand;
    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let egress = fixture.profile();
    assert!(!egress.contains(&plugin_rule));
    assert!(egress.contains("(allow network-outbound (remote ip))"));
    assert!(egress.contains("mDNSResponder"));
    assert!(egress.contains("com.apple.trustd.agent"));
    assert!(!egress.contains("(allow network-outbound)"));
    assert!(!egress.contains("(allow mach-lookup)"));
}

#[cfg(unix)]
#[test]
fn plugin_egress_preserves_socket_and_owner_denies() {
    let mut fixture = Fixture::new();
    let (socket, _listener) = fixture.plugin_socket();
    let socket_rule = format!(
        "(allow network-outbound (local unix-socket (literal {})))",
        literal(&socket).unwrap()
    );
    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let profile = fixture.profile();
    let allow = profile
        .find("(allow network-outbound (remote ip))")
        .unwrap();
    assert!(profile.contains(&socket_rule));
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    for owner in admitted.reserved_owner_paths() {
        let path = literal(owner).unwrap();
        let deny = format!("(deny network-outbound (local unix-socket (subpath {path})))");
        assert!(profile.find(&deny).unwrap() > allow);
        let deny_file = format!("(deny file* (subpath {path}))");
        assert!(profile.find(&deny_file).unwrap() > allow);
    }
    fixture.policy.network = NetworkPolicy::Denied;
    let denied = fixture.profile();
    assert!(denied.contains(&socket_rule));
    assert!(!denied.contains("(remote ip)"));
}

struct NoSpawn(AtomicUsize);

impl ProcessRunner for NoSpawn {
    fn run<'a>(
        &'a self,
        _spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(ProcrunError::Unsupported) })
    }
}

#[tokio::test]
async fn invalid_mount_and_wrong_backend_never_dispatch() {
    let mut fixture = Fixture::new();
    let runner = NoSpawn(AtomicUsize::new(0));
    fixture.policy.backend = SandboxBackend::Container;
    let wrong = run_seatbelt(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new("/usr/bin/true"),
        &runner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        wrong,
        Err(SeatbeltError::Policy(SandboxError::PolicyBlocked(_)))
    ));
    fixture.policy.backend = SandboxBackend::Seatbelt;
    fixture
        .policy
        .read_paths
        .push(fixture.base.join("unavailable"));
    let missing = run_seatbelt(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new("/usr/bin/true"),
        &runner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        missing,
        Err(SeatbeltError::Policy(SandboxError::PolicyBlocked(_)))
    ));
    assert_eq!(runner.0.load(Ordering::SeqCst), 0);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_admits_fixture_reads_but_denies_credential_writes_and_owner_reads() {
    let mut fixture = Fixture::new();
    fixture.policy.backend = SandboxBackend::Auto;
    let credential = fixture.base.join("fixture-credential");
    fs::write(&credential, b"invented credential").unwrap();
    fixture.policy.credential_paths.push(credential.clone());
    let owner = fixture.host.app_root.join("api-auth");
    fs::create_dir(&owner).unwrap();
    let private = owner.join("owner.txt");
    fs::write(&private, b"invented owner data").unwrap();
    let read = fixture
        .run("/bin/cat", &[credential.to_str().unwrap()])
        .await;
    assert_eq!(
        read.exit_code,
        0,
        "{}",
        String::from_utf8_lossy(&read.stderr)
    );
    assert_eq!(read.stdout, b"invented credential");
    let write = fixture
        .run("/usr/bin/touch", &[credential.to_str().unwrap()])
        .await;
    assert_ne!(write.exit_code, 0);
    assert_eq!(fs::read(&credential).unwrap(), b"invented credential");
    let denied = fixture.run("/bin/cat", &[private.to_str().unwrap()]).await;
    assert_ne!(denied.exit_code, 0);
    assert!(denied.stdout.is_empty());

    let home = fixture.run("/usr/bin/printenv", &["HOME"]).await;
    assert_eq!(home.exit_code, 0);
    assert_eq!(
        String::from_utf8(home.stdout).unwrap().trim(),
        fixture.host.state_dir.join("home").to_str().unwrap()
    );
    let env = fixture
        .run("/usr/bin/printenv", &["UNAPPROVED_TEST_DATA"])
        .await;
    assert_ne!(env.exit_code, 0);
    assert!(env.stdout.is_empty());
    let output = fixture.policy.working_dir.join("staged");
    let create = fixture
        .run("/usr/bin/touch", &[output.to_str().unwrap()])
        .await;
    assert_eq!(create.exit_code, 0);
    assert!(output.is_file());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_only_plugin_profile_reaches_the_dedicated_local_socket() {
    use std::{
        io::{ErrorKind, Write},
        thread,
        time::{Duration, Instant},
    };

    let mut fixture = Fixture::new();
    let (plugin, plugin_listener) = fixture.plugin_socket();
    let owner = fixture.host.app_root.join("control.sock");
    let owner_listener = std::os::unix::net::UnixListener::bind(&owner).unwrap();
    let other = fixture.policy.working_dir.join("other.sock");
    let other_listener = std::os::unix::net::UnixListener::bind(&other).unwrap();
    for listener in [&plugin_listener, &owner_listener, &other_listener] {
        listener.set_nonblocking(true).unwrap();
    }
    let peer = plugin_listener.try_clone().unwrap();
    let reply = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match peer.accept() {
                Ok((mut stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    stream.write_all(b"invented plugin reply\n").unwrap();
                    return;
                }
                Err(error) if error.kind() == ErrorKind::WouldBlock => {
                    assert!(Instant::now() < deadline, "fixture connect timed out");
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("fixture listener failed: {error}"),
            }
        }
    });
    let ipc = fixture
        .run("/usr/bin/nc", &["-U", "-w", "1", plugin.to_str().unwrap()])
        .await;
    assert_eq!(ipc.exit_code, 0, "{}", String::from_utf8_lossy(&ipc.stderr));
    assert_eq!(ipc.stdout, b"invented plugin reply\n");
    reply.join().unwrap();
    for (path, listener) in [(&owner, &owner_listener), (&other, &other_listener)] {
        let rejected = fixture
            .run("/usr/bin/nc", &["-U", "-w", "1", path.to_str().unwrap()])
            .await;
        assert_ne!(rejected.exit_code, 0);
        assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    }
    fixture.policy.ipc = SandboxIpcProfile::GeneralCommand;
    let rejected = fixture
        .run("/usr/bin/nc", &["-U", "-w", "1", plugin.to_str().unwrap()])
        .await;
    assert_ne!(rejected.exit_code, 0);
    assert_eq!(
        plugin_listener.accept().unwrap_err().kind(),
        ErrorKind::WouldBlock
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_loopback_requires_network_egress() {
    use std::{io::ErrorKind, net::TcpListener};

    let mut fixture = Fixture::new();
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let args = ["-z", "-w", "1", "127.0.0.1", &port];
    let blocked = fixture.run("/usr/bin/nc", &args).await;
    assert_ne!(blocked.exit_code, 0);
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);

    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let allowed = fixture.run("/usr/bin/nc", &args).await;
    assert_eq!(allowed.exit_code, 0);
    assert!(listener.accept().is_ok());
}

#[test]
fn read_only_working_directory_has_no_write_rule() {
    let fixture = Fixture::new();
    let admitted = crate::policy::validate_with_working_access(
        &fixture.policy,
        &fixture.host,
        PluginRootAccess::ReadOnly,
    )
    .unwrap();
    let profile = render_seatbelt_profile(&admitted).unwrap();
    let working = literal(&fixture.policy.working_dir).unwrap();
    assert!(profile.contains(&format!("(allow file-read* (subpath {working}))")));
    assert!(!profile.contains(&format!("(allow file-write* (subpath {working}))")));
}

#[test]
fn general_command_denies_ipc_and_network_and_retains_owner_denies() {
    let fixture = Fixture::new();
    let profile = fixture.profile();
    assert!(
        !profile
            .lines()
            .any(|line| line.starts_with("(allow ") && line.contains("unix-socket"))
    );
    assert!(!profile.contains("(allow network-outbound (remote"));
    assert!(!profile.contains("mach-lookup"));
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    for owner in admitted.reserved_owner_paths() {
        let path = literal(owner).unwrap();
        assert!(profile.contains(&format!("(deny file* (subpath {path}))")));
        assert!(profile.contains(&format!(
            "(deny network-outbound (local unix-socket (subpath {path})))"
        )));
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn system_curl_reaches_loopback_when_egress_is_allowed() {
    use std::io::{Read as _, Write as _};
    let mut fixture = Fixture::new();
    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/probe", listener.local_addr().unwrap());
    let server = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 1024];
        let _ = stream.read(&mut request).unwrap();
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            .unwrap();
    });
    let result = fixture
        .run(
            "/usr/bin/curl",
            &["--silent", "--show-error", "--noproxy", "*", &url],
        )
        .await;
    assert_eq!(result.stdout, b"ok", "{result:?}");
    server.join().unwrap();
}

/// The production profile has no broad socket allow, so default deny would hide
/// an ineffective owner rule. Apply the emitted owner rules on top of an
/// allow-all profile to prove that they block connects by themselves.
#[cfg(target_os = "macos")]
#[test]
fn real_seatbelt_owner_socket_denies_cover_the_whole_subtree() {
    use std::{io::ErrorKind, os::unix::net::UnixListener, process::Command};

    let fixture = Fixture::new();
    let nested = fixture.host.app_root.join("operator/nested");
    fs::create_dir_all(&nested).unwrap();
    let denies = fixture
        .profile()
        .lines()
        .filter(|line| line.starts_with("(deny network-outbound (local unix-socket"))
        .collect::<Vec<_>>()
        .join("\n");
    assert!(!denies.is_empty());
    let profile = format!("(version 1)\n(allow default)\n{denies}\n");
    let connect = |path: &Path| {
        let listener = UnixListener::bind(path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let output = Command::new(BACKEND)
            .args(["-p", &profile, "/usr/bin/nc", "-U", "-w", "1"])
            .arg(path)
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap();
        let accepted = match listener.accept() {
            Ok(_) => true,
            Err(error) if error.kind() == ErrorKind::WouldBlock => false,
            Err(error) => panic!("fixture listener failed: {error}"),
        };
        (accepted, output.status.success())
    };
    // Control: the harness itself connects outside the reserved owner paths.
    assert_eq!(
        connect(&fixture.policy.working_dir.join("w.sock")),
        (true, true)
    );
    for path in [
        fixture.host.app_root.join("control.sock"),
        fixture.host.app_root.join("operator/o.sock"),
        nested.join("n.sock"),
    ] {
        assert_eq!(connect(&path), (false, false), "{}", path.display());
    }
}

#[test]
fn every_writable_path_denies_exec_after_the_general_allow() {
    let mut fixture = Fixture::new();
    let explicit = fixture.base.join("explicit-write");
    let read = fixture.base.join("explicit-read");
    fs::create_dir(&explicit).unwrap();
    fs::create_dir(&read).unwrap();
    fixture.policy.write_paths.push(explicit.clone());
    fixture.policy.read_paths.push(read.clone());
    let profile = fixture.profile();
    let allow = profile.find("(allow process-exec)").unwrap();
    for path in [
        fixture.host.state_dir.clone(),
        fixture.host.state_dir.join("home"),
        fixture.host.state_dir.join("tmp"),
        fixture.policy.working_dir.clone(),
        explicit,
    ] {
        let deny = format!("(deny process-exec (subpath {}))", literal(&path).unwrap());
        assert!(profile.find(&deny).unwrap() > allow, "{}", path.display());
    }
    assert_eq!(profile.matches("(deny process-exec ").count(), 5);
    assert!(!profile.contains(&format!(
        "(deny process-exec (subpath {}))",
        literal(&read).unwrap()
    )));
    assert_eq!(profile.matches("(allow process-exec").count(), 1);
}

#[test]
fn read_only_working_directory_has_no_exec_deny() {
    let fixture = Fixture::new();
    let admitted = crate::policy::validate_with_working_access(
        &fixture.policy,
        &fixture.host,
        PluginRootAccess::ReadOnly,
    )
    .unwrap();
    let profile = render_seatbelt_profile(&admitted).unwrap();
    assert!(!profile.contains(&format!(
        "(deny process-exec (subpath {}))",
        literal(&fixture.policy.working_dir).unwrap()
    )));
    assert!(profile.contains(&format!(
        "(deny process-exec (subpath {}))",
        literal(&fixture.host.state_dir).unwrap()
    )));
}

#[cfg(unix)]
fn executable_script(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    fs::write(path, "#!/bin/sh\necho invented-script-ran\n").unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

#[cfg(unix)]
#[test]
fn programs_under_writable_paths_are_rejected_before_launch() {
    let mut fixture = Fixture::new();
    let explicit = fixture.base.join("explicit-write");
    let read = fixture.base.join("explicit-read");
    let nested = read.join("nested-write");
    for path in [&explicit, &read, &nested] {
        fs::create_dir(path).unwrap();
    }
    fixture.policy.write_paths = vec![explicit.clone(), nested.clone()];
    fixture.policy.read_paths = vec![read.clone()];
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    for directory in [
        &fixture.host.state_dir,
        &fixture.policy.working_dir,
        &explicit,
        &nested,
    ] {
        let program = directory.join("program");
        executable_script(&program);
        assert_eq!(
            require_program(&program, &admitted, None),
            Err(SandboxError::PolicyBlocked(
                "child executable is inside a writable sandbox path"
            )),
            "{}",
            program.display()
        );
    }
    let program = read.join("program");
    executable_script(&program);
    assert_eq!(require_program(&program, &admitted, None), Ok(false));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn real_seatbelt_denies_exec_from_writable_paths_only() {
    let mut fixture = Fixture::new();
    let read = fixture.base.join("explicit-read");
    let explicit = fixture.base.join("explicit-write");
    fs::create_dir(&read).unwrap();
    fs::create_dir(&explicit).unwrap();
    fixture.policy.read_paths.push(read.clone());
    fixture.policy.write_paths.push(explicit.clone());
    let temp = fixture.host.state_dir.join("tmp");
    // `exec` makes the shell's status reflect the kernel's decision.
    let exec = "exec \"$1\"";

    let allowed = read.join("script");
    executable_script(&allowed);
    let result = fixture
        .run("/bin/sh", &["-c", exec, "sh", allowed.to_str().unwrap()])
        .await;
    assert_eq!(
        result.exit_code,
        0,
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(result.stdout, b"invented-script-ran\n");

    // Create the private temporary directory before placing a script in it.
    assert!(temp.is_dir());
    for directory in [
        fixture.policy.working_dir.clone(),
        temp,
        fixture.host.state_dir.join("home"),
        explicit,
    ] {
        let script = directory.join("script");
        executable_script(&script);
        let result = fixture
            .run("/bin/sh", &["-c", exec, "sh", script.to_str().unwrap()])
            .await;
        assert_ne!(result.exit_code, 0, "{}", script.display());
        assert!(result.stdout.is_empty(), "{}", script.display());
        // The same bytes remain readable: only direct execution is refused.
        let read = fixture.run("/bin/cat", &[script.to_str().unwrap()]).await;
        assert_eq!(read.exit_code, 0, "{}", script.display());
    }
}
