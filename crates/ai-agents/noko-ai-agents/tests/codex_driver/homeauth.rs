#![cfg(unix)]

use noko_ai_agents::{
    core::{AuthCoordinationPolicy, CodexError, HomeKeptReason},
    driver::codex::{
        home::{AuthBaseline, IsolatedHome},
        homeauth::{HomeAuthHooks, NoopHomeAuthHooks, close_home},
    },
    executor::AclProbe,
};
use std::{
    os::{fd::BorrowedFd, unix::fs::PermissionsExt},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

struct Probe;
impl AclProbe for Probe {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(false)
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(true)
    }
}
struct FailingSync(AtomicBool);
impl HomeAuthHooks for FailingSync {
    fn before_durability_confirmation(&self) -> std::io::Result<()> {
        if self.0.load(Ordering::SeqCst) {
            Err(std::io::Error::other("injected"))
        } else {
            Ok(())
        }
    }
}
fn digest(bytes: &[u8]) -> [u8; 32] {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .try_into()
        .unwrap()
}
fn auth(path: &std::path::Path, contents: &[u8]) {
    std::fs::write(path, contents).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
}
struct Fixture {
    _tmp: tempfile::TempDir,
    shared: std::path::PathBuf,
    home: IsolatedHome,
}
fn fixture(policy: AuthCoordinationPolicy, candidate: &[u8]) -> Fixture {
    let tmp = tempfile::tempdir().unwrap();
    let shared = tmp.path().join("shared");
    let container = tmp.path().join("container");
    let private = container.join("private");
    std::fs::create_dir(&shared).unwrap();
    std::fs::create_dir(&container).unwrap();
    std::fs::create_dir(&private).unwrap();
    for path in [&shared, &container, &private] {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let baseline = br#"{"token":"baseline"}"#;
    auth(&shared.join("auth.json"), baseline);
    auth(&private.join("auth.json"), candidate);
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::metadata(&shared).unwrap();
    Fixture {
        _tmp: tmp,
        shared: shared.clone(),
        home: IsolatedHome {
            private_dir: private,
            linked_entries: vec![],
            baseline: Some(AuthBaseline {
                user_home_path: shared,
                staged_user_home_identity: (metadata.dev(), metadata.ino()),
                baseline_digest: digest(baseline),
            }),
            coordination: policy,
        },
    }
}
fn reason(result: Result<(), CodexError>) -> HomeKeptReason {
    match result.unwrap_err() {
        CodexError::HomeKept { reason, .. } => reason,
        other => panic!("unexpected error: {other}"),
    }
}
#[tokio::test]
async fn unchanged_preserves_external_refresh() {
    let mut f = fixture(
        AuthCoordinationPolicy::SharedWriterUnverified,
        br#"{"token":"baseline"}"#,
    );
    auth(&f.shared.join("auth.json"), br#"{"token":"external"}"#);
    close_home(
        &mut f.home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert_eq!(
        std::fs::read(f.shared.join("auth.json")).unwrap(),
        br#"{"token":"external"}"#
    );
    assert!(!f.home.private_dir.exists());
}
#[tokio::test]
async fn unverified_writer_is_refused_without_lock() {
    let mut f = fixture(
        AuthCoordinationPolicy::SharedWriterUnverified,
        br#"{"token":"new"}"#,
    );
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::CoordinationUnavailable
    );
    assert!(!f.shared.join(".noko-auth.lock").exists());
    assert!(f.home.private_dir.exists());
}
#[tokio::test]
async fn changed_credential_is_published_and_conflicts_are_preserved() {
    let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
    close_home(
        &mut f.home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert_eq!(
        std::fs::read(f.shared.join("auth.json")).unwrap(),
        br#"{"token":"new"}"#
    );
    assert!(!f.home.private_dir.exists());
    let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
    auth(&f.shared.join("auth.json"), br#"{"token":"external"}"#);
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::DestinationConflict
    );
    assert!(f.home.private_dir.exists());
}
#[tokio::test]
async fn replaced_destination_is_rejected_before_lock() {
    for candidate in [
        br#"{"token":"baseline"}"#.as_slice(),
        br#"{"token":"new"}"#.as_slice(),
    ] {
        let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
        std::fs::rename(&f.shared, f.shared.with_extension("old")).unwrap();
        std::fs::create_dir(&f.shared).unwrap();
        std::fs::set_permissions(&f.shared, std::fs::Permissions::from_mode(0o700)).unwrap();
        auth(&f.shared.join("auth.json"), candidate);
        assert_eq!(
            reason(
                close_home(
                    &mut f.home,
                    &Probe,
                    &NoopHomeAuthHooks,
                    &noko_clock::SystemClock
                )
                .await
            ),
            HomeKeptReason::WriteFailed
        );
        assert!(!f.shared.join(".noko-auth.lock").exists());
        assert!(f.home.private_dir.exists());
    }
}
#[tokio::test]
async fn durability_retry_preserves_recovery_copy() {
    let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
    let hooks = Arc::new(FailingSync(AtomicBool::new(true)));
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                hooks.as_ref(),
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::DurabilityUnconfirmed
    );
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                hooks.as_ref(),
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::DurabilityUnconfirmed
    );
    hooks.0.store(false, Ordering::SeqCst);
    close_home(
        &mut f.home,
        &Probe,
        hooks.as_ref(),
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert!(!f.home.private_dir.exists());
}

#[tokio::test]
async fn nested_vendor_lock_and_symlink_escape() {
    let mut f = fixture(
        AuthCoordinationPolicy::VerifiedVendorLock {
            lock_rel_path: "locks/vendor.lock".into(),
        },
        br#"{"token":"new"}"#,
    );
    std::fs::create_dir(f.shared.join("locks")).unwrap();
    auth(&f.shared.join("locks/vendor.lock"), b"");
    close_home(
        &mut f.home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert_eq!(
        std::fs::read(f.shared.join("auth.json")).unwrap(),
        br#"{"token":"new"}"#
    );
    let mut f = fixture(
        AuthCoordinationPolicy::VerifiedVendorLock {
            lock_rel_path: "locks/vendor.lock".into(),
        },
        br#"{"token":"new"}"#,
    );
    let outside = f._tmp.path().join("outside");
    std::fs::create_dir(&outside).unwrap();
    auth(&outside.join("vendor.lock"), b"");
    std::os::unix::fs::symlink(&outside, f.shared.join("locks")).unwrap();
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::LockFailed
    );
    assert_eq!(
        std::fs::read(f.shared.join("auth.json")).unwrap(),
        br#"{"token":"baseline"}"#
    );
}

#[tokio::test]
async fn retries_removal_of_empty_container() {
    let mut f = fixture(
        AuthCoordinationPolicy::NokoExclusive,
        br#"{"token":"baseline"}"#,
    );
    let container = f.home.private_dir.parent().unwrap().to_path_buf();
    std::fs::remove_file(f.home.private_dir.join("auth.json")).unwrap();
    std::fs::remove_dir(&f.home.private_dir).unwrap();
    std::fs::write(container.join("other"), b"keep").unwrap();
    assert_eq!(
        reason(
            close_home(
                &mut f.home,
                &Probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::WriteFailed
    );
    assert!(container.join("other").exists());
    std::fs::remove_file(container.join("other")).unwrap();
    close_home(
        &mut f.home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert!(!container.exists());
    close_home(
        &mut f.home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
}

struct ReplaceLock(std::path::PathBuf);
impl HomeAuthHooks for ReplaceLock {
    fn after_lock_acquired(&self) -> std::io::Result<()> {
        let lock = self.0.join(".noko-auth.lock");
        std::fs::rename(&lock, self.0.join("old.lock"))?;
        std::fs::write(&lock, b"")?;
        std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o600))
    }
}

#[tokio::test]
async fn replaced_canonical_lock_is_rejected_before_publication() {
    let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
    let hook = ReplaceLock(f.shared.clone());
    assert_eq!(
        reason(close_home(&mut f.home, &Probe, &hook, &noko_clock::SystemClock).await),
        HomeKeptReason::LockFailed
    );
    assert_eq!(
        std::fs::read(f.shared.join("auth.json")).unwrap(),
        br#"{"token":"baseline"}"#
    );
    assert!(f.home.private_dir.exists());
}

#[tokio::test]
async fn untrusted_staged_credentials_are_preserved_and_never_published() {
    for kind in ["symlink", "permissions", "invalid_json", "oversize"] {
        let mut f = fixture(AuthCoordinationPolicy::NokoExclusive, br#"{"token":"new"}"#);
        let staged = f.home.private_dir.join("auth.json");
        let target = f._tmp.path().join("outside");
        match kind {
            "symlink" => {
                auth(&target, br#"{"token":"outside"}"#);
                std::fs::remove_file(&staged).unwrap();
                std::os::unix::fs::symlink(&target, &staged).unwrap();
            }
            "permissions" => {
                std::fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o644)).unwrap();
            }
            "invalid_json" => auth(&staged, b"not json"),
            "oversize" => auth(&staged, &vec![b' '; 1_048_577]),
            _ => unreachable!(),
        }
        assert_eq!(
            reason(
                close_home(
                    &mut f.home,
                    &Probe,
                    &NoopHomeAuthHooks,
                    &noko_clock::SystemClock
                )
                .await
            ),
            HomeKeptReason::UntrustedSource,
            "{kind}"
        );
        assert!(f.home.private_dir.exists(), "{kind}");
        assert_eq!(
            std::fs::read(f.shared.join("auth.json")).unwrap(),
            br#"{"token":"baseline"}"#,
            "{kind}"
        );
        assert!(!f.shared.join(".noko-auth.lock").exists(), "{kind}");
        if kind == "symlink" {
            assert_eq!(std::fs::read(target).unwrap(), br#"{"token":"outside"}"#);
        }
    }
}

#[tokio::test]
async fn external_refresh_conflicts_with_in_place_and_renamed_staged_updates() {
    for atomic in [false, true] {
        let mut f = fixture(
            AuthCoordinationPolicy::NokoExclusive,
            br#"{"token":"baseline"}"#,
        );
        let staged = f.home.private_dir.join("auth.json");
        let candidate = br#"{"token":"candidate"}"#;
        if atomic {
            let replacement = f.home.private_dir.join("replacement.json");
            auth(&replacement, candidate);
            std::fs::rename(replacement, &staged).unwrap();
        } else {
            auth(&staged, candidate);
        }
        let external = br#"{"token":"external"}"#;
        auth(&f.shared.join("auth.json"), external);
        assert_eq!(
            reason(
                close_home(
                    &mut f.home,
                    &Probe,
                    &NoopHomeAuthHooks,
                    &noko_clock::SystemClock
                )
                .await
            ),
            HomeKeptReason::DestinationConflict,
            "atomic: {atomic}"
        );
        assert_eq!(
            std::fs::read(&staged).unwrap(),
            candidate,
            "atomic: {atomic}"
        );
        assert_eq!(
            std::fs::read(f.shared.join("auth.json")).unwrap(),
            external,
            "atomic: {atomic}"
        );
    }
}

fn provision_fixture() -> (
    tempfile::TempDir,
    noko_ai_agents::core::EnvMap,
    std::path::PathBuf,
) {
    let root = tempfile::tempdir().unwrap();
    let shared = root.path().join("shared");
    std::fs::create_dir(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = noko_ai_agents::core::EnvMap::new();
    env.insert("HOME".into(), root.path().to_string_lossy().into_owned());
    env.insert("CODEX_HOME".into(), shared.to_string_lossy().into_owned());
    (root, env, shared)
}

#[tokio::test]
async fn optional_missing_and_signed_out_auth_remove_home_without_writing() {
    use noko_ai_agents::driver::codex::home::{AuthMode, provision};
    for optional in [true, false] {
        let (_root, env, shared) = provision_fixture();
        let original = br#"{"token":"original"}"#;
        if !optional {
            auth(&shared.join("auth.json"), original);
        }
        let mut home = provision(
            &env,
            if optional {
                AuthMode::Optional
            } else {
                AuthMode::Required
            },
            true,
            AuthCoordinationPolicy::NokoExclusive,
            Arc::new(Probe),
        )
        .unwrap();
        if optional {
            assert!(home.baseline.is_none());
        } else {
            assert!(home.baseline.is_some());
            std::fs::remove_file(home.private_dir.join("auth.json")).unwrap();
        }
        let private = home.private_dir.clone();
        let container = private.parent().unwrap().to_path_buf();
        close_home(
            &mut home,
            &Probe,
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock,
        )
        .await
        .unwrap();
        assert!(!private.exists());
        assert!(!container.exists());
        assert!(!shared.join(".noko-auth.lock").exists());
        if optional {
            assert!(!shared.join("auth.json").exists());
        } else {
            assert_eq!(std::fs::read(shared.join("auth.json")).unwrap(), original);
        }
    }
}

#[tokio::test]
async fn non_ephemeral_teardown_preserves_linked_user_data() {
    use noko_ai_agents::driver::codex::home::{AuthMode, provision};
    let (_root, env, shared) = provision_fixture();
    auth(&shared.join("auth.json"), br#"{"token":"original"}"#);
    std::fs::create_dir(shared.join("sessions")).unwrap();
    std::fs::create_dir(shared.join("thread-writer-locks")).unwrap();
    let entries: [(&str, &[u8]); 3] = [
        ("sessions/thread.jsonl", b"thread contents"),
        ("session_index.jsonl", b"index contents"),
        ("thread-writer-locks/lock1", b"lock contents"),
    ];
    for (path, contents) in entries {
        std::fs::write(shared.join(path), contents).unwrap();
    }
    let mut home = provision(
        &env,
        AuthMode::Required,
        false,
        AuthCoordinationPolicy::NokoExclusive,
        Arc::new(Probe),
    )
    .unwrap();
    for name in ["sessions", "session_index.jsonl", "thread-writer-locks"] {
        assert!(home.linked_entries.iter().any(|entry| entry == name));
        assert!(
            std::fs::symlink_metadata(home.private_dir.join(name))
                .unwrap()
                .file_type()
                .is_symlink()
        );
    }
    let private = home.private_dir.clone();
    let container = private.parent().unwrap().to_path_buf();
    close_home(
        &mut home,
        &Probe,
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert!(!private.exists());
    assert!(!container.exists());
    assert!(!shared.join(".noko-auth.lock").exists());
    for (path, contents) in entries {
        assert_eq!(std::fs::read(shared.join(path)).unwrap(), contents);
    }
}
