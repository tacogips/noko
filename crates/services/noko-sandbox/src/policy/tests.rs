use super::*;
use std::fs;

struct Fixture {
    _directory: tempfile::TempDir,
    root: PathBuf,
    host: HostPaths,
}

#[test]
fn command_allows_missing_app_root_but_reserves_control_paths() {
    let fixture = Fixture::new();
    fs::remove_dir(&fixture.host.app_root).unwrap();
    let mut policy = fixture.policy();
    let admit = |policy: &SandboxPolicy| {
        validate_with_working_access(policy, &fixture.host, PluginRootAccess::ReadOnly)
    };
    assert!(admit(&policy).is_ok());
    policy.read_paths.push(fixture.host.app_root.clone());
    assert!(admit(&policy).is_err());
    policy.read_paths.clear();
    policy
        .write_paths
        .push(fixture.host.app_root.join("operator"));
    assert!(admit(&policy).is_err());
    policy.write_paths.clear();
    policy.ipc = SandboxIpcProfile::PluginIpc;
    assert!(admit(&policy).is_err());
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir_in("/tmp").unwrap();
        let root = directory.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: root.join("home/.noko/nokoapp"),
            owner_home: root.join("home"),
            state_dir: root.join("state"),
        };
        for dir in [&host.app_root, &host.state_dir, &root.join("work")] {
            fs::create_dir_all(dir).unwrap();
        }
        Self {
            _directory: directory,
            root,
            host,
        }
    }

    fn policy(&self) -> SandboxPolicy {
        SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: self.root.join("work"),
            read_paths: Vec::new(),
            write_paths: Vec::new(),
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: HashMap::new(),
        }
    }
}

#[test]
fn returns_physical_paths_and_only_requested_or_generated_environment() {
    let fixture = Fixture::new();
    let mut policy = fixture.policy();
    let read = fixture.root.join("read");
    let credentials = fixture.root.join("fixture-credential");
    let future_write = fixture.root.join("future/nested");
    fs::create_dir(&read).unwrap();
    fs::write(&credentials, b"invented fixture").unwrap();
    policy.read_paths.extend([read.clone(), read.clone()]);
    policy.write_paths.push(future_write.clone());
    policy.credential_paths.push(credentials.clone());
    policy
        .environment
        .insert("FIXTURE_MODE".into(), "explicit".into());
    let admitted = validate_sandbox_policy(&policy, &fixture.host).unwrap();
    assert_eq!(admitted.backend(), SandboxBackend::Auto);
    assert_eq!(admitted.network(), NetworkPolicy::Denied);
    assert_eq!(admitted.ipc(), SandboxIpcProfile::GeneralCommand);
    assert_eq!(admitted.working_dir(), policy.working_dir);
    assert_eq!(admitted.read_paths(), [read]);
    assert_eq!(
        admitted.credential_paths(),
        std::slice::from_ref(&credentials)
    );
    assert!(admitted.write_paths().contains(&future_write));
    assert!(!admitted.write_paths().contains(&credentials));
    assert!(admitted.write_paths().contains(&policy.working_dir));
    assert!(admitted.write_paths().contains(&fixture.host.state_dir));
    assert_eq!(admitted.home_dir(), fixture.host.state_dir.join("home"));
    assert_eq!(admitted.temp_dir(), fixture.host.state_dir.join("tmp"));
    assert!(!admitted.inherit_env());
    assert_eq!(admitted.environment().len(), 5);
    assert_eq!(admitted.environment()["FIXTURE_MODE"], "explicit");
    assert_eq!(
        admitted.environment()["HOME"],
        admitted.home_dir().to_str().unwrap()
    );
    for key in ["TMPDIR", "TMP", "TEMP"] {
        assert_eq!(
            admitted.environment()[key],
            admitted.temp_dir().to_str().unwrap()
        );
    }
    assert!(admitted.plugin_socket().is_none());
}

#[test]
fn rejects_invalid_mount_paths_and_missing_credentials() {
    let fixture = Fixture::new();
    for invalid in [
        PathBuf::new(),
        PathBuf::from("."),
        PathBuf::from("/"),
        fixture.root.join("work").join(".."),
        fixture.root.join("line\nbreak"),
        fixture.root.join("delete\u{7f}control"),
    ] {
        let mut policy = fixture.policy();
        policy.working_dir.clone_from(&invalid);
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
        let mut policy = fixture.policy();
        policy.read_paths.push(invalid.clone());
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
        let mut policy = fixture.policy();
        policy.write_paths.push(invalid.clone());
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
        let mut policy = fixture.policy();
        policy.credential_paths.push(invalid);
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    }
    let mut policy = fixture.policy();
    policy.credential_paths.push(fixture.root.join("missing"));
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
}

#[test]
fn rejects_owner_path_equal_ancestors_and_descendants_in_every_mount_class() {
    let fixture = Fixture::new();
    for owner in [
        fixture.host.app_root.join("control.sock"),
        fixture.host.app_root.join("operator"),
        fixture.host.app_root.join("api-auth"),
        fixture.host.owner_home.join(".noko/web-auth"),
    ] {
        let child = owner.join("inside");
        fs::create_dir_all(&child).unwrap();
        for path in [owner.clone(), owner.parent().unwrap().to_owned(), child] {
            let mut policy = fixture.policy();
            policy.working_dir.clone_from(&path);
            assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
            let mut policy = fixture.policy();
            policy.read_paths.push(path.clone());
            assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
            let mut policy = fixture.policy();
            policy.write_paths.push(path.clone());
            assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
            let mut policy = fixture.policy();
            policy.deny_write_paths.push(path.clone());
            assert_eq!(
                validate_sandbox_policy(&policy, &fixture.host).err(),
                Some(SandboxError::PolicyBlocked(
                    "sandbox path overlaps a reserved host path"
                ))
            );
            let mut policy = fixture.policy();
            policy.credential_paths.push(path);
            assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
        }
        let adjacent = owner.with_extension("independent");
        fs::create_dir_all(&adjacent).unwrap();
        let mut policy = fixture.policy();
        policy.read_paths.push(adjacent);
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_ok());
    }
}

#[test]
fn container_rejects_nested_write_denies() {
    let fixture = Fixture::new();
    let mut policy = fixture.policy();
    policy.backend = SandboxBackend::Container;
    policy
        .deny_write_paths
        .push(fixture.root.join("work/config"));
    assert_eq!(
        validate_sandbox_policy(&policy, &fixture.host).err(),
        Some(SandboxError::PolicyBlocked(
            "container backend cannot enforce nested write denies"
        ))
    );
}

#[test]
fn credentials_cannot_share_writable_ancestors_descendants_or_implicit_roots() {
    let fixture = Fixture::new();
    let directory = fixture.root.join("shared");
    let child = directory.join("child");
    fs::create_dir_all(&child).unwrap();
    for (credential, write) in [
        (directory.clone(), directory.clone()),
        (directory.clone(), child.clone()),
        (child, directory),
    ] {
        let mut policy = fixture.policy();
        policy.credential_paths.push(credential);
        policy.write_paths.push(write);
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    }
    for credential in [
        fixture.root.join("work/cred"),
        fixture.host.state_dir.join("home/cred"),
        fixture.host.state_dir.join("tmp/cred"),
    ] {
        fs::create_dir_all(&credential).unwrap();
        let mut policy = fixture.policy();
        policy.credential_paths.push(credential);
        assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    }
}

#[cfg(unix)]
#[test]
fn rejects_symlink_shares_and_resolves_physical_owner_reservations() {
    use std::os::unix::fs::symlink;

    let fixture = Fixture::new();
    let actual = fixture.root.join("physical-owner");
    fs::create_dir(&actual).unwrap();
    symlink(&actual, fixture.host.app_root.join("operator")).unwrap();
    let admitted = validate_sandbox_policy(&fixture.policy(), &fixture.host).unwrap();
    assert!(admitted.reserved_owner_paths().contains(&actual));
    let mut policy = fixture.policy();
    policy.read_paths.push(actual);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());

    let alias = fixture.root.join("workspace-alias");
    symlink(fixture.root.join("work"), &alias).unwrap();
    let mut policy = fixture.policy();
    policy.working_dir.clone_from(&alias);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    let mut policy = fixture.policy();
    policy.write_paths.push(alias.join("not-yet-present"));
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    let mut policy = fixture.policy();
    policy.credential_paths.push(alias);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());

    symlink(
        fixture.host.app_root.join("operator"),
        fixture.host.state_dir.join("home"),
    )
    .unwrap();
    assert!(validate_sandbox_policy(&fixture.policy(), &fixture.host).is_err());
}

#[cfg(unix)]
#[test]
fn only_the_ipc_profile_receives_the_exact_dedicated_socket() {
    use std::os::unix::net::UnixListener;

    let fixture = Fixture::new();
    let plugin = fixture.host.app_root.join("plugin");
    let socket = plugin.join("plugin-api.sock");
    fs::create_dir(&plugin).unwrap();
    let mut policy = fixture.policy();
    policy.ipc = SandboxIpcProfile::PluginIpc;
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    fs::write(&socket, b"not a socket").unwrap();
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
    fs::remove_file(&socket).unwrap();

    let _listener = UnixListener::bind(&socket).unwrap();
    let admitted = validate_sandbox_policy(&policy, &fixture.host).unwrap();
    assert_eq!(admitted.plugin_socket(), Some(socket.as_path()));
    assert_eq!(
        admitted.environment()["NOKO_SOCKET_PATH"],
        socket.to_str().unwrap()
    );
    assert!(!admitted.write_paths().contains(&socket));
    assert!(
        !admitted
            .environment()
            .contains_key("NOKO_PLUGIN_AUTH_TOKEN")
    );

    let mut general = fixture.policy();
    let admitted = validate_sandbox_policy(&general, &fixture.host).unwrap();
    assert!(admitted.plugin_socket().is_none());
    assert!(!admitted.environment().contains_key("NOKO_SOCKET_PATH"));
    general.read_paths.push(plugin);
    assert!(validate_sandbox_policy(&general, &fixture.host).is_err());
    policy.write_paths.push(socket);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
}

#[test]
fn rejects_reserved_and_invalid_environment_entries() {
    let fixture = Fixture::new();
    for key in [
        "HOME",
        "TMPDIR",
        "TMP",
        "TEMP",
        "LD_PRELOAD",
        "DYLD_INSERT_LIBRARIES",
        "NOKO_SOCKET_PATH",
        "NOKO_API_URL",
        "NOKO_PLUGIN_AUTH_TOKEN",
        "NOKO_WORKFLOW_WORKING_DIR",
        "NOKO_SANDBOX_TEST",
        "NOKO_CONTAINER_RUNTIME",
        "NOKO_DEFAULT_CONTAINER_PROFILE",
        "RIELA_ADDON_STATE_DIR",
        "VEMNA_ADDON_STATE_DIR",
        "",
        "BAD=KEY",
        "3INVALID",
    ] {
        let mut policy = fixture.policy();
        policy.environment.insert(key.into(), "invented".into());
        assert!(
            validate_sandbox_policy(&policy, &fixture.host).is_err(),
            "{key}"
        );
    }
    let mut policy = fixture.policy();
    policy
        .environment
        .insert("FIXTURE".into(), "bad\0value".into());
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
}

#[cfg(target_os = "macos")]
#[test]
fn macos_system_aliases_compare_against_their_physical_writable_roots() {
    let fixture = Fixture::new();
    let directory = tempfile::tempdir_in("/tmp").unwrap();
    let physical = directory.path().canonicalize().unwrap();
    let alias = Path::new("/tmp").join(physical.file_name().unwrap());
    let mut policy = fixture.policy();
    policy.read_paths.push(alias.clone());
    let admitted = validate_sandbox_policy(&policy, &fixture.host).unwrap();
    assert_eq!(admitted.read_paths(), std::slice::from_ref(&physical));
    policy.credential_paths.push(physical);
    policy.write_paths.push(alias);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
}

#[cfg(unix)]
#[test]
fn credentials_cannot_alias_a_writable_file_by_identity() {
    let fixture = Fixture::new();
    let credential = fixture.root.join("credential");
    let alias = fixture.root.join("independent-name");
    fs::write(&credential, b"invented fixture").unwrap();
    fs::hard_link(&credential, &alias).unwrap();
    let mut policy = fixture.policy();
    policy.credential_paths.push(credential);
    policy.write_paths.push(alias);
    assert!(validate_sandbox_policy(&policy, &fixture.host).is_err());
}

#[cfg(unix)]
#[test]
fn dangling_owner_alias_blocks_admission() {
    use std::os::unix::fs::symlink;

    let fixture = Fixture::new();
    symlink(
        fixture.root.join("not-created"),
        fixture.host.app_root.join("operator"),
    )
    .unwrap();
    assert!(validate_sandbox_policy(&fixture.policy(), &fixture.host).is_err());
}

#[test]
fn read_only_working_directory_rejects_overlapping_write_grants() {
    let fixture = Fixture::new();
    let mut policy = fixture.policy();
    let allowed_write = fixture.root.join("separate-write");
    fs::create_dir(&allowed_write).unwrap();
    policy.write_paths.push(allowed_write.clone());
    let admitted =
        validate_with_working_access(&policy, &fixture.host, PluginRootAccess::ReadOnly).unwrap();
    assert!(admitted.read_paths().contains(&policy.working_dir));
    assert!(!admitted.write_paths().contains(&policy.working_dir));
    assert!(admitted.write_paths().contains(&allowed_write));
    policy.write_paths.push(policy.working_dir.clone());
    assert!(
        validate_with_working_access(&policy, &fixture.host, PluginRootAccess::ReadOnly).is_err()
    );
}
