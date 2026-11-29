#![cfg(unix)]

use noko_ai_agents::{
    core::{AuthCoordinationPolicy, CodexError, EnvMap, HomeKeptReason},
    driver::codex::{
        home::{AuthMode, IsolatedHome, provision},
        homeauth::{HomeAuthHooks, NoopHomeAuthHooks, close_home},
    },
    executor::AclProbe,
};
use std::{
    os::{
        fd::BorrowedFd,
        unix::fs::{MetadataExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    sync::Arc,
};

const BASE: &[u8] = br#"{"token":"baseline"}"#;
const FIRST: &[u8] = br#"{"token":"first"}"#;
const SECOND: &[u8] = br#"{"token":"second"}"#;

fn unsupported() -> noko_fsafe::FsafeError {
    noko_fsafe::FsafeError::Io {
        op: "acl",
        path: "test".into(),
        source: std::io::Error::from_raw_os_error(rustix::io::Errno::OPNOTSUPP.raw_os_error()),
    }
}
struct Probe {
    fail_identity: Option<(u64, u64)>,
    fail_parent: bool,
}
impl AclProbe for Probe {
    fn has_extended_acl(&self, fd: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        let stat = rustix::fs::fstat(fd).unwrap();
        if self.fail_identity == Some((stat.st_dev as u64, stat.st_ino)) {
            Err(unsupported())
        } else {
            Ok(false)
        }
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        if self.fail_parent {
            Err(unsupported())
        } else {
            Ok(true)
        }
    }
}
fn probe() -> Arc<dyn AclProbe> {
    Arc::new(Probe {
        fail_identity: None,
        fail_parent: false,
    })
}
fn write_auth(path: &Path, bytes: &[u8]) {
    std::fs::write(path, bytes).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
}
struct Fixture {
    root: tempfile::TempDir,
    shared: PathBuf,
    env: EnvMap,
}
impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let shared = root.path().join("shared");
        std::fs::create_dir(&shared).unwrap();
        std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o700)).unwrap();
        write_auth(&shared.join("auth.json"), BASE);
        let mut env = EnvMap::new();
        env.insert("HOME".into(), root.path().to_string_lossy().into_owned());
        env.insert("CODEX_HOME".into(), shared.to_string_lossy().into_owned());
        Self { root, shared, env }
    }
    fn stage(&self, xdg: &str, bytes: &[u8]) -> IsolatedHome {
        let mut env = self.env.clone();
        env.insert(
            "XDG_STATE_HOME".into(),
            self.root.path().join(xdg).to_string_lossy().into_owned(),
        );
        let home = provision(
            &env,
            AuthMode::Required,
            true,
            AuthCoordinationPolicy::NokoExclusive,
            probe(),
        )
        .unwrap();
        write_auth(&home.private_dir.join("auth.json"), bytes);
        home
    }
}
fn identity(path: &Path) -> (u64, u64) {
    let metadata = std::fs::metadata(path).unwrap();
    (metadata.dev(), metadata.ino())
}
fn reason(result: Result<(), CodexError>) -> HomeKeptReason {
    match result.unwrap_err() {
        CodexError::HomeKept { reason, .. } => reason,
        other => panic!("unexpected error: {other}"),
    }
}
struct BeforePublish;
impl HomeAuthHooks for BeforePublish {
    fn before_publish(&self) -> std::io::Result<()> {
        Err(std::io::Error::other("injected"))
    }
}
#[tokio::test]
async fn failed_before_publish_retains_baseline_and_can_retry() {
    let f = Fixture::new();
    let mut home = f.stage("state", FIRST);
    assert_eq!(
        reason(
            close_home(
                &mut home,
                probe().as_ref(),
                &BeforePublish,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::WriteFailed
    );
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
    assert!(home.private_dir.exists());
    close_home(
        &mut home,
        probe().as_ref(),
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await
    .unwrap();
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), FIRST);
}
#[tokio::test]
async fn unsupported_acl_at_credential_boundaries_fails_closed() {
    for target in 0..4 {
        let f = Fixture::new();
        let mut home = f.stage("state", FIRST);
        let path = match target {
            0 => home.private_dir.clone(),
            1 => home.private_dir.join("auth.json"),
            2 => f.shared.clone(),
            _ => f.shared.join("auth.json"),
        };
        let probe = Probe {
            fail_identity: Some(identity(&path)),
            fail_parent: false,
        };
        assert!(
            close_home(
                &mut home,
                &probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
            .is_err()
        );
        assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
        assert!(home.private_dir.exists());
    }
    let f = Fixture::new();
    let parent_probe = Arc::new(Probe {
        fail_identity: None,
        fail_parent: true,
    });
    assert!(
        provision(
            &f.env,
            AuthMode::Required,
            true,
            AuthCoordinationPolicy::NokoExclusive,
            parent_probe
        )
        .is_err()
    );
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
}
#[tokio::test]
async fn distinct_xdg_state_dirs_converge_on_destination_lock() {
    let f = Fixture::new();
    let mut first = f.stage("one", FIRST);
    let mut second = f.stage("two", SECOND);
    let acl = probe();
    let (a, b) = tokio::join!(
        close_home(
            &mut first,
            acl.as_ref(),
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock
        ),
        close_home(
            &mut second,
            acl.as_ref(),
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock
        )
    );
    assert!(a.is_ok() ^ b.is_ok());
    let failure = if a.is_err() { reason(a) } else { reason(b) };
    assert_eq!(failure, HomeKeptReason::DestinationConflict);
    let actual = std::fs::read(f.shared.join("auth.json")).unwrap();
    assert!(actual == FIRST || actual == SECOND);
    assert!(f.shared.join(".noko-auth.lock").is_file());
    assert!(!f.root.path().join("one").exists());
    assert!(!f.root.path().join("two").exists());
}

// Invoked by the parent test in independent test processes so the file lock,
// rather than task scheduling within a single process, coordinates publication.
#[tokio::test]
async fn cross_process_worker() {
    let Ok(root) = std::env::var("NOKO_CROSS_PROCESS_ROOT") else {
        return;
    };
    let name = std::env::var("NOKO_CROSS_PROCESS_NAME").unwrap();
    let root = PathBuf::from(root);
    let mut env = EnvMap::new();
    env.insert("HOME".into(), root.to_string_lossy().into_owned());
    env.insert(
        "CODEX_HOME".into(),
        root.join("shared").to_string_lossy().into_owned(),
    );
    env.insert(
        "XDG_STATE_HOME".into(),
        root.join(format!("state-{name}"))
            .to_string_lossy()
            .into_owned(),
    );
    let mut home = provision(
        &env,
        AuthMode::Required,
        true,
        AuthCoordinationPolicy::NokoExclusive,
        probe(),
    )
    .unwrap();
    let candidate = if name == "first" { FIRST } else { SECOND };
    write_auth(&home.private_dir.join("auth.json"), candidate);
    std::fs::write(root.join(format!("ready-{name}")), b"ready").unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    while !root.join("release").exists() {
        assert!(std::time::Instant::now() < deadline, "release timed out");
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let result = close_home(
        &mut home,
        probe().as_ref(),
        &NoopHomeAuthHooks,
        &noko_clock::SystemClock,
    )
    .await;
    let label = match result {
        Ok(()) => {
            assert!(!home.private_dir.exists());
            "published"
        }
        Err(CodexError::HomeKept {
            reason: HomeKeptReason::DestinationConflict,
            ..
        }) => {
            assert!(home.private_dir.exists());
            assert_eq!(
                std::fs::read(home.private_dir.join("auth.json")).unwrap(),
                candidate
            );
            "conflict"
        }
        other => panic!("unexpected close result: {other:?}"),
    };
    std::fs::write(root.join(format!("result-{name}")), label).unwrap();
}

struct ChildGuard(Vec<std::process::Child>);
impl Drop for ChildGuard {
    fn drop(&mut self) {
        for child in &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[test]
fn distinct_xdg_processes_serialize_on_destination_lock() {
    let f = Fixture::new();
    let mut children = ChildGuard(Vec::new());
    for name in ["first", "second"] {
        children.0.push(
            std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "homeauth_extra::cross_process_worker",
                    "--nocapture",
                ])
                .env("NOKO_CROSS_PROCESS_ROOT", f.root.path())
                .env("NOKO_CROSS_PROCESS_NAME", name)
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .spawn()
                .unwrap(),
        );
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    while !f.root.path().join("ready-first").exists()
        || !f.root.path().join("ready-second").exists()
    {
        assert!(
            std::time::Instant::now() < deadline,
            "workers did not stage"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    std::fs::write(f.root.path().join("release"), b"go").unwrap();
    for child in &mut children.0 {
        loop {
            if let Some(status) = child.try_wait().unwrap() {
                assert!(status.success(), "worker failed: {status}");
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "worker close timed out"
            );
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    }
    let first = std::fs::read_to_string(f.root.path().join("result-first")).unwrap();
    let second = std::fs::read_to_string(f.root.path().join("result-second")).unwrap();
    assert!(
        (first == "published" && second == "conflict")
            || (first == "conflict" && second == "published")
    );
    let actual = std::fs::read(f.shared.join("auth.json")).unwrap();
    assert_eq!(actual, if first == "published" { FIRST } else { SECOND });
    assert!(f.shared.join(".noko-auth.lock").is_file());
}

struct BoundaryProbe {
    target: Option<(u64, u64)>,
    publication_dir: Option<PathBuf>,
    unsupported: bool,
}
impl AclProbe for BoundaryProbe {
    fn has_extended_acl(&self, fd: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        let stat = rustix::fs::fstat(fd).unwrap();
        let id = (stat.st_dev as u64, stat.st_ino);
        let is_publication = self.publication_dir.as_ref().is_some_and(|dir| {
            std::fs::read_dir(dir).unwrap().any(|entry| {
                let entry = entry.unwrap();
                let name = entry.file_name();
                let name = name.to_string_lossy();
                name.starts_with(".noko-auth-")
                    && name.ends_with(".tmp")
                    && identity(&entry.path()) == id
            })
        });
        if is_publication {
            assert_eq!(
                stat.st_size, 0,
                "publication temp must be empty before ACL check"
            );
        }
        if self.target == Some(id) || is_publication {
            if self.unsupported {
                Err(unsupported())
            } else {
                Ok(true)
            }
        } else {
            Ok(false)
        }
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(true)
    }
}

#[tokio::test]
async fn close_acl_present_and_unsupported_fail_at_each_boundary() {
    for target in 0..6 {
        for unsupported in [false, true] {
            let f = Fixture::new();
            let mut home = f.stage("state", FIRST);
            let lock = f.shared.join(".noko-auth.lock");
            if target == 4 {
                write_auth(&lock, b"");
            }
            let path = match target {
                0 => Some(home.private_dir.clone()),
                1 => Some(home.private_dir.join("auth.json")),
                2 => Some(f.shared.clone()),
                3 => Some(f.shared.join("auth.json")),
                4 => Some(lock),
                _ => None,
            };
            let probe = BoundaryProbe {
                target: path.as_deref().map(identity),
                publication_dir: (target == 5).then(|| f.shared.clone()),
                unsupported,
            };
            let result = close_home(
                &mut home,
                &probe,
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock,
            )
            .await;
            let expected = match target {
                0 | 1 => HomeKeptReason::UntrustedSource,
                2 | 3 | 5 => HomeKeptReason::WriteFailed,
                4 => HomeKeptReason::LockFailed,
                _ => unreachable!(),
            };
            assert_eq!(
                reason(result),
                expected,
                "boundary {target}, unsupported {unsupported}"
            );
            if target <= 2 {
                assert!(!f.shared.join(".noko-auth.lock").exists());
            }
            assert!(
                std::fs::read_dir(&f.shared).unwrap().all(|entry| {
                    let name = entry.unwrap().file_name();
                    let name = name.to_string_lossy();
                    !(name.starts_with(".noko-auth-") && name.ends_with(".tmp"))
                }),
                "publication temp was left behind"
            );
            assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
            assert_eq!(
                std::fs::read(home.private_dir.join("auth.json")).unwrap(),
                FIRST
            );
        }
    }
}

struct ProvisionProbe {
    root: PathBuf,
    target: usize,
    unsupported: bool,
}
impl AclProbe for ProvisionProbe {
    fn has_extended_acl(&self, fd: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        let stat = rustix::fs::fstat(fd).unwrap();
        let id = (stat.st_dev as u64, stat.st_ino);
        let shared = self.root.join("shared");
        let mut paths = vec![shared.clone(), shared.join("auth.json")];
        for container in std::fs::read_dir(&self.root).unwrap().flatten() {
            if container
                .file_name()
                .to_string_lossy()
                .starts_with(".noko-codex-container-")
            {
                let container = container.path();
                paths.push(container.clone());
                if let Ok(entries) = std::fs::read_dir(container) {
                    for private in entries.flatten() {
                        if private
                            .file_name()
                            .to_string_lossy()
                            .starts_with("noko-codex-home-")
                        {
                            let private = private.path();
                            paths.push(private.clone());
                            let stage = private.join(".noko-auth-stage");
                            if stage.exists() {
                                paths.push(stage);
                            }
                        }
                    }
                }
            }
        }
        if paths
            .get(self.target)
            .is_some_and(|path| identity(path) == id)
        {
            if self.target == 4 {
                assert_eq!(
                    stat.st_size, 0,
                    "staging temp must be empty before ACL check"
                );
            }
            if self.unsupported {
                Err(unsupported())
            } else {
                Ok(true)
            }
        } else {
            Ok(false)
        }
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        if self.target == 5 {
            if self.unsupported {
                Err(unsupported())
            } else {
                Ok(false)
            }
        } else {
            Ok(true)
        }
    }
}

#[test]
fn provisioning_acl_present_and_unsupported_fail_at_each_boundary() {
    for target in 0..6 {
        for unsupported in [false, true] {
            let f = Fixture::new();
            let result = provision(
                &f.env,
                AuthMode::Required,
                true,
                AuthCoordinationPolicy::NokoExclusive,
                Arc::new(ProvisionProbe {
                    root: f.root.path().to_owned(),
                    target,
                    unsupported,
                }),
            );
            assert!(
                result.is_err(),
                "boundary {target}, unsupported {unsupported}"
            );
            assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
            assert!(!f.shared.join(".noko-auth.lock").exists());
        }
    }
}

#[tokio::test]
async fn in_place_and_rename_updates_publish_durably() {
    for rename in [false, true] {
        let f = Fixture::new();
        let mut home = f.stage("state", BASE);
        let staged = home.private_dir.join("auth.json");
        if rename {
            let replacement = home.private_dir.join("replacement");
            write_auth(&replacement, FIRST);
            std::fs::rename(replacement, staged).unwrap();
        } else {
            write_auth(&staged, FIRST);
        }
        close_home(
            &mut home,
            probe().as_ref(),
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock,
        )
        .await
        .unwrap();
        assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), FIRST);
        assert!(!home.private_dir.exists());
    }
}

struct FailDurability;
impl HomeAuthHooks for FailDurability {
    fn before_durability_confirmation(&self) -> std::io::Result<()> {
        Err(std::io::Error::other("injected sync failure"))
    }
}
#[tokio::test]
async fn competing_write_after_unconfirmed_publication_preserves_recovery() {
    let f = Fixture::new();
    let mut home = f.stage("state", FIRST);
    assert_eq!(
        reason(
            close_home(
                &mut home,
                probe().as_ref(),
                &FailDurability,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::DurabilityUnconfirmed
    );
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), FIRST);
    write_auth(&f.shared.join("auth.json"), SECOND);
    assert_eq!(
        reason(
            close_home(
                &mut home,
                probe().as_ref(),
                &NoopHomeAuthHooks,
                &noko_clock::SystemClock
            )
            .await
        ),
        HomeKeptReason::DestinationConflict
    );
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), SECOND);
    assert_eq!(
        std::fs::read(home.private_dir.join("auth.json")).unwrap(),
        FIRST
    );
}

#[tokio::test]
async fn replacement_preserves_both_directories_and_original_controls_succeed() {
    for replacement in [BASE, FIRST] {
        let f = Fixture::new();
        let mut home = f.stage("state", FIRST);
        let original = f.root.path().join("original");
        std::fs::rename(&f.shared, &original).unwrap();
        std::fs::create_dir(&f.shared).unwrap();
        std::fs::set_permissions(&f.shared, std::fs::Permissions::from_mode(0o700)).unwrap();
        write_auth(&f.shared.join("auth.json"), replacement);
        assert_eq!(
            reason(
                close_home(
                    &mut home,
                    probe().as_ref(),
                    &NoopHomeAuthHooks,
                    &noko_clock::SystemClock
                )
                .await
            ),
            HomeKeptReason::WriteFailed
        );
        assert_eq!(std::fs::read(original.join("auth.json")).unwrap(), BASE);
        assert_eq!(
            std::fs::read(f.shared.join("auth.json")).unwrap(),
            replacement
        );
        assert!(!f.shared.join(".noko-auth.lock").exists());
        assert!(home.private_dir.exists());
    }
    for initial in [BASE, FIRST] {
        let f = Fixture::new();
        let mut home = f.stage("state", FIRST);
        write_auth(&f.shared.join("auth.json"), initial);
        close_home(
            &mut home,
            probe().as_ref(),
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock,
        )
        .await
        .unwrap();
        assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), FIRST);
        assert!(!home.private_dir.exists());
    }
}

#[test]
fn vendor_lock_external_writer_worker() {
    let Ok(root) = std::env::var("NOKO_VENDOR_WRITER_ROOT") else {
        return;
    };
    let root = PathBuf::from(root);
    let lock = noko_flock::LockFile::open(&root.join("shared/vendor.lock")).unwrap();
    lock.lock(noko_flock::LockMode::Exclusive).unwrap();
    std::fs::write(root.join("vendor-held"), b"held").unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    while !root.join("vendor-release").exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "vendor release timed out"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    write_auth(&root.join("shared/auth.json"), SECOND);
    lock.unlock().unwrap();
}

#[tokio::test]
async fn verified_vendor_lock_serializes_external_writer() {
    let f = Fixture::new();
    write_auth(&f.shared.join("vendor.lock"), b"");
    let mut env = f.env.clone();
    env.insert(
        "XDG_STATE_HOME".into(),
        f.root.path().join("state").to_string_lossy().into_owned(),
    );
    let mut home = provision(
        &env,
        AuthMode::Required,
        true,
        AuthCoordinationPolicy::VerifiedVendorLock {
            lock_rel_path: "vendor.lock".into(),
        },
        probe(),
    )
    .unwrap();
    write_auth(&home.private_dir.join("auth.json"), FIRST);
    let mut child = ChildGuard(vec![
        std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "homeauth_extra::vendor_lock_external_writer_worker",
                "--nocapture",
            ])
            .env("NOKO_VENDOR_WRITER_ROOT", f.root.path())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap(),
    ]);
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !f.root.path().join("vendor-held").exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "external lock not acquired"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let task = tokio::spawn(async move {
        let result = close_home(
            &mut home,
            probe().as_ref(),
            &NoopHomeAuthHooks,
            &noko_clock::SystemClock,
        )
        .await;
        (home, result)
    });
    tokio::time::sleep(std::time::Duration::from_millis(150)).await;
    assert!(!task.is_finished());
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), BASE);
    std::fs::write(f.root.path().join("vendor-release"), b"release").unwrap();
    let (home, result) = tokio::time::timeout(std::time::Duration::from_secs(6), task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reason(result), HomeKeptReason::DestinationConflict);
    assert_eq!(std::fs::read(f.shared.join("auth.json")).unwrap(), SECOND);
    assert_eq!(
        std::fs::read(home.private_dir.join("auth.json")).unwrap(),
        FIRST
    );
    assert!(child.0[0].wait().unwrap().success());
}
