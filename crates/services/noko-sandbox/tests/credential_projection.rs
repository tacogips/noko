#![cfg(unix)]

use std::{
    collections::HashMap,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

use noko_sandbox::{
    CredentialFileMode, CredentialProjection, HostPaths, NetworkPolicy, SandboxBackend,
    SandboxIpcProfile, SandboxPolicy, validate_sandbox_policy,
};
use noko_workflow::instance::sandbox::Credential;

struct Fixture {
    _temp: tempfile::TempDir,
    parent: PathBuf,
    host: HostPaths,
    source: PathBuf,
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
        let working_dir = base.join("work");
        let parent = base.join("projection");
        for path in [
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
            &working_dir,
            &parent,
        ] {
            fs::create_dir(path).unwrap();
        }
        let source = base.join("host credential");
        fs::write(&source, b"fixture bytes").unwrap();
        let policy = SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![source.clone()],
            environment: HashMap::new(),
        };
        Self {
            _temp: temp,
            parent,
            host,
            source,
            policy,
        }
    }

    fn credential(&self, target: &str) -> Credential {
        Credential {
            source: self.source.to_str().unwrap().to_owned(),
            home_path: target.to_owned(),
        }
    }

    fn empty(&self) -> bool {
        self.parent.read_dir().unwrap().next().is_none()
    }
}

fn mode(path: &Path) -> u32 {
    fs::symlink_metadata(path).unwrap().permissions().mode() & 0o777
}

#[test]
fn both_private_modes_are_verified_and_cleanup_is_deterministic() {
    let fixture = Fixture::new();
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    for (file_mode, permissions) in [
        (CredentialFileMode::OwnerReadOnly, 0o400),
        (CredentialFileMode::OwnerReadWrite, 0o600),
    ] {
        let projection = CredentialProjection::stage(
            &fixture.parent,
            &policy,
            &[fixture.credential(".vendor/access")],
            file_mode,
        )
        .unwrap();
        let entry = &projection.entries().unwrap()[0];
        assert_eq!(entry.home_path(), ".vendor/access");
        assert_eq!(mode(entry.path()), permissions);
        assert_eq!(mode(entry.path().parent().unwrap()), 0o700);
        let staging = entry.path().parent().unwrap().parent().unwrap();
        assert_eq!(mode(staging), 0o700);
        let directory = noko_fsafe::Root::open(entry.path().parent().unwrap(), true, None).unwrap();
        assert!(!directory.has_extended_acl().unwrap());
        assert!(directory.stat_regular_without_acl("value").is_ok());
        assert!(
            staging
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("noko-credentials-")
        );
        assert_eq!(fs::read(entry.path()).unwrap(), b"fixture bytes");
        if file_mode == CredentialFileMode::OwnerReadOnly {
            projection.close().unwrap();
        } else {
            drop(projection);
        }
        assert!(fixture.empty());
        assert_eq!(fs::read(&fixture.source).unwrap(), b"fixture bytes");
    }
}

#[test]
fn blocks_replaced_unauthorized_and_conflicting_sources_before_stage() {
    let fixture = Fixture::new();
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let mode = CredentialFileMode::OwnerReadOnly;
    let invalid_targets = ["../outside", "/absolute", "./dot", "a//b", "a\nline"];
    for target in invalid_targets {
        assert!(
            CredentialProjection::stage(
                &fixture.parent,
                &policy,
                &[fixture.credential(target)],
                mode
            )
            .is_err()
        );
    }
    assert!(
        CredentialProjection::stage(
            &fixture.parent,
            &policy,
            &[fixture.credential("p"), fixture.credential("p/file")],
            mode
        )
        .is_err()
    );
    assert!(
        CredentialProjection::stage(
            policy.state_dir(),
            &policy,
            &[fixture.credential("p")],
            mode
        )
        .is_err()
    );
    let not_approved = fixture.parent.join("not-approved");
    fs::write(&not_approved, b"synthetic").unwrap();
    let outside = Credential {
        source: not_approved.to_str().unwrap().to_owned(),
        home_path: "ok".to_owned(),
    };
    assert!(CredentialProjection::stage(&fixture.parent, &policy, &[outside], mode).is_err());
    fs::remove_file(not_approved).unwrap();

    fs::rename(&fixture.source, fixture.source.with_extension("original")).unwrap();
    fs::write(&fixture.source, b"fixture bytes").unwrap();
    assert!(
        CredentialProjection::stage(&fixture.parent, &policy, &[fixture.credential("p")], mode)
            .is_err()
    );
    assert!(fixture.empty());
}

#[test]
fn aggregate_limit_and_projected_identity_fail_closed() {
    let mut fixture = Fixture::new();
    let large = fixture.source.with_extension("large");
    let file = fs::File::create_new(&large).unwrap();
    file.set_len(64 * 1024 * 1024).unwrap();
    fixture.policy.credential_paths.push(large.clone());
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let oversized = Credential {
        source: large.to_str().unwrap().to_owned(),
        home_path: "large".to_owned(),
    };
    let mode = CredentialFileMode::OwnerReadOnly;
    // The first copy has spent part of the shared quota before the second is denied.
    assert!(
        CredentialProjection::stage(
            &fixture.parent,
            &policy,
            &[fixture.credential("first"), oversized],
            mode
        )
        .is_err()
    );
    assert!(fixture.empty());

    let projection =
        CredentialProjection::stage(&fixture.parent, &policy, &[fixture.credential("p")], mode)
            .unwrap();
    let file = projection.entries().unwrap()[0].path().to_owned();
    let entry = file.parent().unwrap();
    fs::set_permissions(entry, fs::Permissions::from_mode(0o750)).unwrap();
    assert!(projection.entries().is_err());
    fs::set_permissions(entry, fs::Permissions::from_mode(0o700)).unwrap();
    fs::rename(&file, file.with_extension("original")).unwrap();
    fs::write(&file, b"fixture bytes").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o400)).unwrap();
    assert!(projection.entries().is_err());
    projection.close().unwrap();
    assert!(fixture.empty());
}

#[cfg(target_os = "macos")]
#[test]
fn inherited_acl_blocks_staging_and_extended_acl_blocks_handoff() {
    use std::process::Command;

    fn acl(path: &Path, arguments: &[&str]) {
        assert!(
            Command::new("/bin/chmod")
                .args(arguments)
                .arg(path)
                .status()
                .unwrap()
                .success()
        );
    }

    let fixture = Fixture::new();
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let stage = || {
        CredentialProjection::stage(
            &fixture.parent,
            &policy,
            &[fixture.credential("fixture")],
            CredentialFileMode::OwnerReadOnly,
        )
    };
    acl(
        &fixture.parent,
        &["+a", "everyone allow read,file_inherit,directory_inherit"],
    );
    assert!(matches!(
        stage(),
        Err(noko_sandbox::SandboxError::PolicyBlocked(
            "credential staging parent has an unsafe ACL or changed"
        ))
    ));
    assert!(fixture.empty());
    acl(&fixture.parent, &["-N"]);

    let projection = stage().unwrap();
    let file = projection.entries().unwrap()[0].path().to_owned();
    let entry = file.parent().unwrap();
    let staging = entry.parent().unwrap();
    for directory in [staging, entry] {
        acl(directory, &["+a", "everyone allow list"]);
        assert!(projection.entries().is_err());
        acl(directory, &["-N"]);
        assert!(projection.entries().is_ok());
    }
    acl(&file, &["+a", "everyone allow read"]);
    assert!(projection.entries().is_err());
    acl(&file, &["-N"]);
    projection.close().unwrap();
    assert!(fixture.empty());
}
