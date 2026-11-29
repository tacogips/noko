#![cfg(unix)]

use noko_ai_agents::{
    core::{AuthCoordinationPolicy, CodexError, EnvMap},
    driver::codex::home::{AuthMode, provision},
    executor::AclProbe,
};
use std::{
    os::{fd::BorrowedFd, unix::fs::PermissionsExt},
    sync::Arc,
};

struct Probe {
    parent_safe: bool,
    extended: Result<bool, ()>,
}
impl AclProbe for Probe {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        self.extended
            .map_err(|()| noko_fsafe::FsafeError::InvalidPath)
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(self.parent_safe)
    }
}
fn clean_probe() -> Arc<dyn AclProbe> {
    Arc::new(Probe {
        parent_safe: true,
        extended: Ok(false),
    })
}
fn setup() -> (tempfile::TempDir, EnvMap, std::path::PathBuf) {
    let root = tempfile::tempdir().unwrap();
    let user = root.path().join("user");
    std::fs::create_dir(&user).unwrap();
    std::fs::set_permissions(&user, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = user.join("auth.json");
    std::fs::write(&path, br#"{"token":"original"}"#).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let mut env = EnvMap::new();
    env.insert("HOME".into(), root.path().to_string_lossy().into_owned());
    env.insert("CODEX_HOME".into(), user.to_string_lossy().into_owned());
    (root, env, user)
}

#[test]
fn stages_credentials_and_links_only_thread_storage() {
    use std::os::unix::fs::MetadataExt;
    let (_root, env, user) = setup();
    std::fs::write(user.join("session_index.jsonl"), b"index").unwrap();
    std::fs::write(user.join("config.toml"), b"excluded").unwrap();
    let home = provision(
        &env,
        AuthMode::Required,
        false,
        AuthCoordinationPolicy::NokoExclusive,
        clean_probe(),
    )
    .unwrap();
    let auth = home.private_dir.join("auth.json");
    assert!(
        std::fs::symlink_metadata(&auth)
            .unwrap()
            .file_type()
            .is_file()
    );
    assert_eq!(std::fs::read(&auth).unwrap(), br#"{"token":"original"}"#);
    assert_eq!(std::fs::metadata(&auth).unwrap().mode() & 0o777, 0o600);
    let metadata = std::fs::metadata(&user).unwrap();
    assert_eq!(
        home.baseline.unwrap().staged_user_home_identity,
        (metadata.dev(), metadata.ino())
    );
    assert!(
        std::fs::symlink_metadata(home.private_dir.join("sessions"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert!(
        std::fs::symlink_metadata(home.private_dir.join("session_index.jsonl"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert!(!home.private_dir.join("config.toml").exists());
    std::fs::write(auth, br#"{"token":"changed"}"#).unwrap();
    assert_eq!(
        std::fs::read(user.join("auth.json")).unwrap(),
        br#"{"token":"original"}"#
    );
}

#[test]
fn ephemeral_and_optional_home_omit_links_and_auth() {
    let (_root, env, user) = setup();
    std::fs::remove_file(user.join("auth.json")).unwrap();
    let home = provision(
        &env,
        AuthMode::Optional,
        true,
        AuthCoordinationPolicy::SharedWriterUnverified,
        clean_probe(),
    )
    .unwrap();
    assert!(home.baseline.is_none());
    assert!(home.linked_entries.is_empty());
    assert!(!home.private_dir.join("auth.json").exists());
    assert!(matches!(
        provision(
            &env,
            AuthMode::Required,
            true,
            AuthCoordinationPolicy::SharedWriterUnverified,
            clean_probe()
        ),
        Err(CodexError::AuthFileNotFound(_))
    ));
}

#[test]
fn acl_refusal_and_probe_errors_fail_closed() {
    let (_root, env, user) = setup();
    for probe in [
        Probe {
            parent_safe: false,
            extended: Ok(false),
        },
        Probe {
            parent_safe: true,
            extended: Ok(true),
        },
        Probe {
            parent_safe: true,
            extended: Err(()),
        },
    ] {
        assert!(
            provision(
                &env,
                AuthMode::Required,
                false,
                AuthCoordinationPolicy::NokoExclusive,
                Arc::new(probe)
            )
            .is_err()
        );
        assert_eq!(
            std::fs::read(user.join("auth.json")).unwrap(),
            br#"{"token":"original"}"#
        );
    }
}

#[test]
fn provisioning_rejects_untrusted_auth_sources() {
    for kind in ["symlink", "permissions", "invalid_json", "oversize"] {
        let (root, env, user) = setup();
        let auth = user.join("auth.json");
        let target = root.path().join("outside");
        let expected = match kind {
            "symlink" => {
                std::fs::write(&target, br#"{"token":"outside"}"#).unwrap();
                std::fs::remove_file(&auth).unwrap();
                std::os::unix::fs::symlink(&target, &auth).unwrap();
                br#"{"token":"outside"}"#.to_vec()
            }
            "permissions" => {
                std::fs::set_permissions(&auth, std::fs::Permissions::from_mode(0o644)).unwrap();
                br#"{"token":"original"}"#.to_vec()
            }
            "invalid_json" => {
                std::fs::write(&auth, b"not json").unwrap();
                b"not json".to_vec()
            }
            "oversize" => {
                let bytes = vec![b' '; 1_048_577];
                std::fs::write(&auth, &bytes).unwrap();
                bytes
            }
            _ => unreachable!(),
        };
        assert!(
            provision(
                &env,
                AuthMode::Required,
                true,
                AuthCoordinationPolicy::NokoExclusive,
                clean_probe()
            )
            .is_err(),
            "{kind}"
        );
        assert_eq!(std::fs::read(&auth).unwrap(), expected, "{kind}");
        assert!(!user.join(".noko-auth.lock").exists(), "{kind}");
        if kind == "symlink" {
            assert!(
                std::fs::symlink_metadata(auth)
                    .unwrap()
                    .file_type()
                    .is_symlink()
            );
        }
    }
}

#[test]
fn staging_parent_accepts_safe_extended_acl() {
    use std::os::{fd::AsFd, unix::fs::MetadataExt};

    struct SafeParentAcl((u64, u64));
    impl AclProbe for SafeParentAcl {
        fn has_extended_acl(&self, fd: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
            let stat = rustix::fs::fstat(fd).unwrap();
            Ok((stat.st_dev as u64, stat.st_ino) == self.0)
        }
        fn staging_parent_acl_safe(
            &self,
            _: BorrowedFd<'_>,
        ) -> Result<bool, noko_fsafe::FsafeError> {
            Ok(true)
        }
    }

    let (root, env, user) = setup();
    let meta = std::fs::metadata(root.path()).unwrap();
    let probe = Arc::new(SafeParentAcl((meta.dev(), meta.ino())));
    let parent = std::fs::File::open(root.path()).unwrap();
    assert!(probe.has_extended_acl(parent.as_fd()).unwrap());
    assert!(probe.staging_parent_acl_safe(parent.as_fd()).unwrap());
    let home = provision(
        &env,
        AuthMode::Required,
        true,
        AuthCoordinationPolicy::NokoExclusive,
        probe,
    )
    .unwrap();
    assert_eq!(
        std::fs::read(home.private_dir.join("auth.json")).unwrap(),
        br#"{"token":"original"}"#
    );
    assert_eq!(
        std::fs::read(user.join("auth.json")).unwrap(),
        br#"{"token":"original"}"#
    );
}
