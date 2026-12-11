use std::{collections::HashMap, fs, path::PathBuf};

use super::{
    command::{Invocation, build, build_browser, supports_identity_mounts},
    seccomp::{ALLOW, Architecture, DENY, KILL_PROCESS, encoded_filter},
};
use crate::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    validate_sandbox_policy,
};
use noko_procrun::CommandSpec;

fn evaluate(program: &[u8], arch: u32, number: u32, domain: u32, kind: u32) -> u32 {
    let mut cursor = 0;
    let mut value = 0;
    loop {
        let instruction = &program[cursor..cursor + 8];
        let code = u16::from_ne_bytes(instruction[..2].try_into().unwrap());
        let operand = u32::from_ne_bytes(instruction[4..].try_into().unwrap());
        cursor += 8;
        match code {
            0x20 => {
                value = match operand {
                    0 => number,
                    4 => arch,
                    16 => domain,
                    24 => kind,
                    _ => panic!("unexpected seccomp_data offset"),
                };
            }
            0x15 => cursor += 8 * usize::from(instruction[if value == operand { 2 } else { 3 }]),
            0x45 => {
                cursor += 8 * usize::from(instruction[if value & operand != 0 { 2 } else { 3 }])
            }
            0x54 => value &= operand,
            0x06 => return operand,
            _ => panic!("unexpected classic BPF instruction"),
        }
    }
}

#[test]
fn classic_bpf_matches_both_architecture_and_ipc_contracts() {
    for arch in [Architecture::X86_64, Architecture::Aarch64] {
        let (audit, socket, pair) = arch.syscalls();
        for profile in [
            SandboxIpcProfile::GeneralCommand,
            SandboxIpcProfile::PluginIpc,
        ] {
            let bytes = encoded_filter(arch, profile, false);
            assert_eq!(bytes.len() % 8, 0);
            let matches = |number, domain, kind| evaluate(&bytes, audit, number, domain, kind);
            assert_eq!(evaluate(&bytes, 0x4000_0003, socket, 2, 1), KILL_PROCESS);
            for number in [425, 426, 427] {
                assert_eq!(matches(number, 0, 0), DENY);
            }
            if matches!(arch, Architecture::X86_64) {
                assert_eq!(matches(0x4000_0000 | socket, 2, 1), DENY);
                assert_eq!(matches(0x4000_0000, 0, 0), DENY);
            }
            assert_eq!(matches(100, 0, 0), ALLOW);
            for domain in [2, 10] {
                assert_eq!(matches(socket, domain, 1), ALLOW);
                assert_eq!(matches(socket, domain, 2), ALLOW);
                assert_eq!(matches(pair, domain, 1), DENY);
            }
            for domain in [0, 16, 17, 40] {
                assert_eq!(matches(socket, domain, 1), DENY);
                assert_eq!(matches(pair, domain, 1), DENY);
            }
            for kind in [0, 2, 3, 5, 0x1001] {
                assert_eq!(matches(socket, 1, kind), DENY);
                assert_eq!(matches(pair, 1, kind), DENY);
            }
            for kind in [1, 0x801, 0x8_0001, 0x8_0801] {
                assert_eq!(matches(pair, 1, kind), ALLOW);
                assert_eq!(
                    matches(socket, 1, kind),
                    if profile == SandboxIpcProfile::PluginIpc {
                        ALLOW
                    } else {
                        DENY
                    },
                );
            }
        }
    }
}

#[test]
fn browser_filter_only_adds_unix_seqpacket_socketpairs() {
    for arch in [Architecture::X86_64, Architecture::Aarch64] {
        let (audit, socket, pair) = arch.syscalls();
        for profile in [
            SandboxIpcProfile::GeneralCommand,
            SandboxIpcProfile::PluginIpc,
        ] {
            let generic = encoded_filter(arch, profile, false);
            let browser = encoded_filter(arch, profile, true);
            for domain in [0, 1, 2, 10, 16, 17, 40] {
                for kind in [0, 1, 2, 3, 5, 0x1001, 0x805, 0x8_0005, 0x8_0805] {
                    assert_eq!(
                        evaluate(&browser, audit, socket, domain, kind),
                        evaluate(&generic, audit, socket, domain, kind)
                    );
                    let expected = if domain == 1 && [5, 0x805, 0x8_0005, 0x8_0805].contains(&kind)
                    {
                        ALLOW
                    } else {
                        evaluate(&generic, audit, pair, domain, kind)
                    };
                    assert_eq!(evaluate(&browser, audit, pair, domain, kind), expected);
                }
            }
        }
    }
}

#[test]
fn version_must_support_verified_descriptor_mounts() {
    for version in [
        b"bubblewrap 0.13.1\n".as_slice(),
        b"bubblewrap 0.14.0",
        b"bubblewrap 1.0.0",
    ] {
        assert!(supports_identity_mounts(version));
    }
    for version in [
        b"bubblewrap 0.13.0".as_slice(),
        b"bubblewrap 0.10.0",
        b"garbage",
        b"bubblewrap 0.13.1.2",
        b"bubblewrap 0.13.1\nother",
        b"bubblewrap 0.13.4294967296",
        b"bubblewrap \xff",
    ] {
        assert!(!supports_identity_mounts(version));
    }
}

#[cfg(unix)]
struct Fixture {
    _root: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
    program: PathBuf,
    credential: PathBuf,
}

#[cfg(unix)]
impl Fixture {
    fn new() -> Self {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir_in("/tmp").unwrap();
        let base = root.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let work = base.join("work");
        for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
            fs::create_dir(path).unwrap();
        }
        for path in ["home", "tmp"] {
            fs::create_dir(host.state_dir.join(path)).unwrap();
            fs::set_permissions(host.state_dir.join(path), fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        let program = work.join("fixture program");
        fs::write(&program, b"fixture only").unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
        let credential = base.join("fixture credential");
        fs::write(&credential, b"invented").unwrap();
        let policy = SandboxPolicy {
            backend: SandboxBackend::Bubblewrap,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![credential.clone()],
            environment: HashMap::from([("FIXTURE".into(), "invented".into())]),
        };
        Self {
            _root: root,
            host,
            policy,
            program,
            credential,
        }
    }

    fn build(&self, command: CommandSpec) -> Result<Invocation, crate::SandboxError> {
        let policy = validate_sandbox_policy(&self.policy, &self.host)?;
        build(
            command,
            std::path::Path::new("/usr/bin/bwrap"),
            &policy,
            vec![],
        )
    }
}

#[cfg(unix)]
#[test]
fn browser_argv_only_allows_nested_user_namespaces() {
    let fixture = Fixture::new();
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let generic = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    let browser = build_browser(
        CommandSpec::new(&fixture.program),
        std::path::Path::new("/usr/bin/bwrap"),
        &policy,
        vec![],
    )
    .unwrap();
    let expected: Vec<_> = generic
        .command
        .args
        .iter()
        .filter(|arg| {
            !matches!(
                arg.as_str(),
                "--disable-userns" | "--assert-userns-disabled"
            )
        })
        .collect();
    assert_eq!(browser.command.args.iter().collect::<Vec<_>>(), expected);
    for flag in ["--disable-userns", "--assert-userns-disabled"] {
        assert!(generic.command.args.iter().any(|arg| arg == flag));
        assert!(!browser.command.args.iter().any(|arg| arg == flag));
    }
    for flag in [
        "--unshare-all",
        "--unshare-user",
        "--cap-drop",
        "ALL",
        "--die-with-parent",
    ] {
        assert!(browser.command.args.iter().any(|arg| arg == flag));
    }
    assert!(!browser.command.args.iter().any(|arg| arg == "--share-net"));
}

#[cfg(unix)]
#[test]
fn argv_and_environment_follow_exact_validated_policy() {
    let mut fixture = Fixture::new();
    let mut command = CommandSpec::new(&fixture.program);
    command.args = vec!["with spaces".into(), "--option;literal".into()];
    command.env = vec![("UNAPPROVED".into(), "fixture".into())];
    command.stdin = Some(b"fixture stdin".to_vec());
    command.stdout_limit = Some(12);
    let Invocation {
        command: built,
        mounts,
    } = fixture.build(command).unwrap();
    assert_eq!(built.path, PathBuf::from("/usr/bin/bwrap"));
    assert_eq!(
        &built.args[..8],
        [
            "--die-with-parent",
            "--new-session",
            "--unshare-all",
            "--unshare-user",
            "--disable-userns",
            "--assert-userns-disabled",
            "--cap-drop",
            "ALL"
        ],
    );
    assert!(
        built
            .args
            .windows(6)
            .any(|args| args == ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"])
    );
    let credentials = fixture.credential.to_str().unwrap();
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    for (index, mount) in mounts.iter().enumerate() {
        let expected_flag = if mount.source == fixture.credential {
            "--ro-bind-fd"
        } else {
            "--bind-fd"
        };
        assert_eq!(Some(mount.identity), admitted.mount_identity(&mount.source));
        let fd = (index + 4).to_string();
        assert!(
            built
                .args
                .windows(3)
                .any(|args| { args == [expected_flag, &fd, mount.destination.to_str().unwrap()] })
        );
    }
    assert!(
        built
            .args
            .windows(3)
            .any(|args| args[0] == "--ro-bind-fd" && args[2] == credentials)
    );
    let work = fixture.policy.working_dir.to_str().unwrap();
    assert_eq!(
        &built.args[built.args.len() - 8..],
        [
            "--chdir",
            work,
            "--seccomp",
            "3",
            "--",
            fixture.program.to_str().unwrap(),
            "with spaces",
            "--option;literal"
        ],
    );
    assert!(!built.args.iter().any(|arg| matches!(
        arg.as_str(),
        "--share-net" | "/bin/sh" | "--bind" | "--ro-bind"
    )));
    assert!(!built.inherit_env);
    assert!(built.dir.is_none());
    assert!(built.env.contains(&("FIXTURE".into(), "invented".into())));
    assert!(built.env.iter().any(|(k,v)| k == "HOME" && v == fixture.host.state_dir.join("home").to_str().unwrap()));
    assert!(
        !built
            .env
            .iter()
            .any(|(key, _)| key == "UNAPPROVED" || key == "NOKO_SOCKET_PATH")
    );
    assert_eq!(built.stdin.as_deref(), Some(b"fixture stdin".as_slice()));
    assert_eq!(built.stdout_limit, Some(12));

    let socket = fixture.host.app_root.join("plugin/plugin-api.sock");
    fs::create_dir(socket.parent().unwrap()).unwrap();
    let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    fixture.policy.ipc = SandboxIpcProfile::PluginIpc;
    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let Invocation {
        command: built,
        mounts: plugin_mounts,
    } = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    let socket = socket.to_str().unwrap();
    assert_eq!(plugin_mounts.len(), mounts.len() + 1);
    assert_eq!(
        plugin_mounts.last().unwrap().destination.to_str().unwrap(),
        socket
    );
    assert_eq!(
        plugin_mounts.last().unwrap().source.to_str().unwrap(),
        socket
    );
    assert!(
        built
            .args
            .windows(3)
            .any(|args| args[0] == "--bind-fd" && args[2] == socket)
    );
    assert!(built.args.iter().any(|arg| arg == "--share-net"));
    assert!(
        !built
            .args
            .iter()
            .any(|arg| arg == fixture.host.app_root.to_str().unwrap()
                || arg.contains("control.sock"))
    );
    assert!(
        built
            .env
            .contains(&("NOKO_SOCKET_PATH".into(), socket.into()))
    );
}

#[cfg(unix)]
#[test]
fn nested_write_denies_follow_writable_mounts_and_missing_paths_fail_closed() {
    use super::command::Access;
    let mut fixture = Fixture::new();
    let root = fixture.policy.working_dir.clone();
    let config = root.join("config");
    let hooks = root.join("hooks");
    fs::write(&config, b"fixture").unwrap();
    fs::create_dir(&hooks).unwrap();
    fixture.policy.deny_write_paths = vec![config.clone(), hooks.clone()];
    let invocation = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    let writable = invocation
        .mounts
        .iter()
        .position(|mount| mount.destination == root && mount.access == Access::ReadWrite)
        .unwrap();
    for path in [config, hooks] {
        let denied = invocation
            .mounts
            .iter()
            .position(|mount| mount.destination == path && mount.access == Access::ReadOnly)
            .unwrap();
        assert!(denied > writable);
    }
    fixture.policy.deny_write_paths.push(root.join("missing"));
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
    fixture.policy.deny_write_paths.pop();
    let link = root.join("link");
    std::os::unix::fs::symlink(root.join("config"), &link).unwrap();
    fixture.policy.deny_write_paths.push(link);
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
}

#[cfg(unix)]
#[test]
fn invalid_mount_and_reserved_owner_are_rejected_before_command_construction() {
    use super::command::{Access, Mount};

    let mut fixture = Fixture::new();
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let attempted_system = Mount {
        source: fixture.host.app_root.clone(),
        destination: fixture.host.app_root.clone(),
        access: Access::ReadOnly,
        identity: admitted
            .mount_identity(&fixture.policy.working_dir)
            .unwrap(),
    };
    assert!(
        build(
            CommandSpec::new(&fixture.program),
            std::path::Path::new("/usr/bin/bwrap"),
            &admitted,
            vec![attempted_system],
        )
        .is_err()
    );
    fixture
        .policy
        .read_paths
        .push(fixture.host.app_root.clone());
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
    fixture.policy.read_paths = vec![fixture.policy.working_dir.join("missing")];
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
    fixture.policy.read_paths.clear();
    let mut command = CommandSpec::new(&fixture.program);
    command
        .extra_files
        .push(fs::File::open(&fixture.program).unwrap().into());
    assert!(fixture.build(command).is_err());
    let root = fixture.policy.working_dir.parent().unwrap();
    let mounting_parent = root.join("mount");
    let child = mounting_parent.join("child");
    fs::create_dir_all(&child).unwrap();
    fixture.policy.read_paths = vec![mounting_parent];
    fixture.policy.write_paths = vec![child];
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
    fixture.policy.read_paths.clear();
    fixture.policy.write_paths.clear();
    let credentials_dir = root.join("credentials");
    fs::create_dir(&credentials_dir).unwrap();
    let nested_credential = credentials_dir.join("nested");
    fs::write(&nested_credential, b"invented").unwrap();
    fixture.policy.read_paths = vec![credentials_dir];
    fixture.policy.credential_paths = vec![nested_credential];
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
    fixture.policy.read_paths.clear();
    fixture.policy.backend = SandboxBackend::Seatbelt;
    assert!(fixture.build(CommandSpec::new(&fixture.program)).is_err());
}

#[cfg(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
#[test]
fn seccomp_descriptor_is_sealed_and_rewound() {
    use std::io::Read;

    use rustix::fs::{SealFlags, fcntl_get_seals};
    let fd = super::seccomp::seccomp_file(SandboxIpcProfile::GeneralCommand, false).unwrap();
    assert_eq!(
        fcntl_get_seals(&fd).unwrap(),
        SealFlags::WRITE | SealFlags::GROW | SealFlags::SHRINK | SealFlags::SEAL,
    );
    let mut file = fs::File::from(fd);
    let mut contents = Vec::new();
    file.read_to_end(&mut contents).unwrap();
    let arch = if cfg!(target_arch = "x86_64") {
        Architecture::X86_64
    } else {
        Architecture::Aarch64
    };
    assert_eq!(
        contents,
        encoded_filter(arch, SandboxIpcProfile::GeneralCommand, false)
    );
}

#[cfg(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
#[tokio::test]
#[ignore = "requires native Linux Bubblewrap and authorized unprivileged user namespaces"]
async fn real_bubblewrap_only_reads_the_admitted_local_fixture() {
    let fixture = Fixture::new();
    let owner = fixture.host.app_root.join("api-auth");
    fs::create_dir(&owner).unwrap();
    let private = owner.join("invented");
    fs::write(&private, b"fixture owner data").unwrap();
    let run = async |program: &str, path: &std::path::Path| {
        let mut command = CommandSpec::new(program);
        command.args.push(path.to_str().unwrap().to_owned());
        super::run_bubblewrap(
            &fixture.policy,
            &fixture.host,
            command,
            &noko_procrun::SystemProcessRunner,
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap()
    };
    let read = run("/usr/bin/cat", &fixture.credential).await;
    assert_eq!(
        read.exit_code,
        0,
        "{}",
        String::from_utf8_lossy(&read.stderr)
    );
    assert_eq!(read.stdout, b"invented");
    let denied = run("/usr/bin/cat", &private).await;
    assert_ne!(denied.exit_code, 0);
    assert!(denied.stdout.is_empty());
    let denied = run("/usr/bin/touch", &fixture.credential).await;
    assert_ne!(denied.exit_code, 0);
    assert_eq!(fs::read(&fixture.credential).unwrap(), b"invented");
}

#[cfg(target_os = "linux")]
#[test]
fn general_command_argv_has_no_network_or_plugin_socket_grant() {
    let mut fixture = Fixture::new();
    fixture.policy.credential_paths.clear();
    let invocation = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    for flag in [
        "--unshare-all",
        "--unshare-user",
        "--new-session",
        "--die-with-parent",
    ] {
        assert!(invocation.command.args.iter().any(|arg| arg == flag));
    }
    assert!(
        !invocation
            .command
            .args
            .iter()
            .any(|arg| arg == "--share-net" || arg.contains("plugin-api.sock"))
    );
    assert!(!invocation.mounts.iter().any(|mount| {
        mount
            .destination
            .to_string_lossy()
            .contains("plugin-api.sock")
    }));
}

#[cfg(target_os = "linux")]
#[test]
fn plugin_argv_shares_network_only_when_granted() {
    let mut fixture = Fixture::new();
    let socket = fixture.host.app_root.join("plugin/plugin-api.sock");
    fs::create_dir(socket.parent().unwrap()).unwrap();
    let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    fixture.policy.ipc = SandboxIpcProfile::PluginIpc;
    fixture.policy.network = NetworkPolicy::EgressAllowed;
    let allowed = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    assert!(allowed.command.args.iter().any(|arg| arg == "--share-net"));
    assert!(
        allowed
            .command
            .args
            .windows(3)
            .any(|args| { args[0] == "--bind-fd" && args[2] == socket.to_str().unwrap() })
    );
    fixture.policy.network = NetworkPolicy::Denied;
    let denied = fixture.build(CommandSpec::new(&fixture.program)).unwrap();
    assert!(!denied.command.args.iter().any(|arg| arg == "--share-net"));
}

#[test]
fn version_denial_names_the_container_backend_alternative() {
    assert!(super::VERSION_REQUIREMENT.contains("0.13.1"));
    assert!(super::VERSION_REQUIREMENT.contains("container sandbox backend"));
}
