#![cfg(unix)]

use noko_google_auth::storage::{
    AclProbe, FsafePrivateStorage, MAX_PRIVATE_FILE_BYTES, PrivateStorage, StorageError,
    read_bounded,
};
use std::os::fd::BorrowedFd;
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;

#[test]
fn read_cap_rejects_growth() {
    let data = vec![0; MAX_PRIVATE_FILE_BYTES as usize + 2];
    let mut input = &data[..];
    assert!(read_bounded(&mut input).is_err());
    assert_eq!(input.len(), 1);
}

#[test]
fn replacement_checks_mode_and_size() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    let storage = FsafePrivateStorage::default();
    storage.write(&path, b"first").unwrap();
    assert_eq!(storage.read(&path).unwrap(), b"first");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o400)).unwrap();
    storage.write(&path, b"second").unwrap();
    assert_eq!(
        std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        storage.write(&path, b"third"),
        Err(StorageError::PermissiveMode)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), b"second");
    assert!(matches!(
        storage.write(&path, &vec![0; MAX_PRIVATE_FILE_BYTES as usize + 1]),
        Err(StorageError::TooLarge)
    ));
}

struct RejectAcl;
impl AclProbe for RejectAcl {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Err(noko_fsafe::FsafeError::Unsupported)
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Err(noko_fsafe::FsafeError::Unsupported)
    }
}

#[test]
fn unverifiable_acl_rejects_before_writing() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    let storage = FsafePrivateStorage::with_acl_probe(Arc::new(RejectAcl));
    assert!(matches!(
        storage.write(&path, b"secret"),
        Err(StorageError::AclUnverifiable)
    ));
    assert!(!path.exists());
}

#[tokio::test]
async fn refresh_lock_persists_and_converges() {
    use std::os::unix::fs::MetadataExt;
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    let lock_path = dir.join("token.lock");
    let storage = FsafePrivateStorage::default();
    let guard = storage
        .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    let before = std::fs::metadata(&lock_path).unwrap();
    assert_eq!(before.mode() & 0o777, 0o600);
    drop(guard);
    let guard = storage
        .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    let after = std::fs::metadata(&lock_path).unwrap();
    assert_eq!((before.dev(), before.ino()), (after.dev(), after.ino()));
    drop(guard);
}

#[test]
fn missing_profile_is_staged_and_unverifiable_parent_rejected() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let blocked = dir.join("blocked").join("token");
    let rejecting = FsafePrivateStorage::with_acl_probe(Arc::new(RejectAcl));
    assert!(matches!(
        rejecting.write(&blocked, b"secret"),
        Err(StorageError::AclUnverifiable)
    ));
    assert!(!dir.join("blocked").exists());
    let path = dir.join("profile").join("token");
    let storage = FsafePrivateStorage::default();
    storage.write(&path, b"secret").unwrap();
    assert_eq!(storage.read(&path).unwrap(), b"secret");
    assert_eq!(
        std::fs::metadata(path.parent().unwrap())
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
}

#[tokio::test]
async fn concurrent_refresh_contenders_share_one_inode() {
    use std::os::unix::fs::MetadataExt;
    use std::time::Duration;
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    let first = FsafePrivateStorage::default();
    let guard = first
        .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    let inode = std::fs::metadata(dir.join("token.lock")).unwrap().ino();
    let child_path = path.clone();
    let child = tokio::spawn(async move {
        let second = FsafePrivateStorage::default();
        second
            .lock_refresh(&child_path, tokio_util::sync::CancellationToken::new())
            .await
            .unwrap()
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(!child.is_finished());
    drop(guard);
    let second = tokio::time::timeout(Duration::from_secs(2), child)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        std::fs::metadata(dir.join("token.lock")).unwrap().ino(),
        inode
    );
    drop(second);
}

#[tokio::test]
async fn refresh_guard_pins_directory_and_refuses_replacement() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let profile = base.join("profile");
    std::fs::create_dir(&profile).unwrap();
    std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = profile.join("token");
    let storage = FsafePrivateStorage::default();
    storage.write(&path, b"old").unwrap();
    let guard = storage
        .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(guard.read().unwrap(), b"old");
    guard.write(b"new").unwrap();
    assert_eq!(guard.read().unwrap(), b"new");
    std::fs::rename(&profile, base.join("moved")).unwrap();
    std::fs::create_dir(&profile).unwrap();
    std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert!(matches!(
        guard.write(b"unsafe"),
        Err(StorageError::DirectoryIdentityChanged)
    ));
    assert!(!path.exists());
    assert_eq!(
        std::fs::read(base.join("moved").join("token")).unwrap(),
        b"new"
    );
}

struct FailChmod;
impl noko_google_auth::storage::StorageHooks for FailChmod {
    fn before_credential_fchmod(&self) -> std::io::Result<()> {
        Err(std::io::Error::other("injected fchmod failure"))
    }
}

#[test]
fn fchmod_failure_cleans_temp_and_preserves_prior_credential() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    FsafePrivateStorage::default().write(&path, b"old").unwrap();
    let storage = FsafePrivateStorage::with_hooks(
        Arc::new(noko_google_auth::storage::FsafeAclProbe),
        Arc::new(FailChmod),
    );
    assert!(storage.write(&path, b"new").is_err());
    assert_eq!(std::fs::read(path).unwrap(), b"old");
    assert_eq!(std::fs::read_dir(dir).unwrap().count(), 1);
}

#[test]
fn umask_child() {
    let Some(base) = std::env::var_os("NOKO_TEST_UMASK_CHILD_DIR") else {
        return;
    };
    let base = std::path::PathBuf::from(base);
    let storage = FsafePrivateStorage::default();
    for profile in ["existing", "missing"] {
        let path = base.join(profile).join("token");
        storage.write(&path, b"private").unwrap();
        assert_eq!(storage.read(&path).unwrap(), b"private");
        assert_eq!(
            std::fs::metadata(path.parent().unwrap())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    runtime.block_on(async {
        let guard = storage
            .lock_refresh(
                &base.join("missing/token"),
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(
            std::fs::metadata(base.join("missing/token.lock"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        drop(guard);
    });
}

#[test]
fn isolated_umask_0477() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    std::fs::create_dir(base.join("existing")).unwrap();
    std::fs::set_permissions(
        base.join("existing"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let run_child = || {
        std::process::Command::new("/bin/sh")
            .arg("-c")
            .arg("umask 0477; exec \"$1\" --exact umask_child --nocapture")
            .arg("umask-test")
            .arg(std::env::current_exe().unwrap())
            .env("NOKO_TEST_UMASK_CHILD_DIR", &base)
            .output()
            .unwrap()
    };
    use std::os::unix::fs::MetadataExt;
    let mut first_inode = None;
    for _ in 0..2 {
        let output = run_child();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed"));
        let metadata = std::fs::metadata(base.join("missing/token.lock")).unwrap();
        let id = (metadata.dev(), metadata.ino());
        if let Some(first) = first_inode {
            assert_eq!(first, id);
        }
        first_inode = Some(id);
    }
}

struct UnsupportedAcl;
impl AclProbe for UnsupportedAcl {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Err(noko_fsafe::FsafeError::Io {
            op: "fgetxattr",
            path: String::new(),
            source: rustix::io::Errno::OPNOTSUPP.into(),
        })
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Err(noko_fsafe::FsafeError::Io {
            op: "fgetxattr",
            path: String::new(),
            source: rustix::io::Errno::OPNOTSUPP.into(),
        })
    }
}

#[tokio::test]
async fn unsupported_acl_prevents_directory_and_lock_creation() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = FsafePrivateStorage::with_acl_probe(Arc::new(UnsupportedAcl));
    let missing = dir.join("missing").join("token");
    assert!(matches!(
        storage.write(&missing, b"secret"),
        Err(StorageError::AclUnverifiable)
    ));
    assert!(!dir.join("missing").exists());
    let existing = dir.join("token");
    assert!(matches!(
        storage.read(&existing),
        Err(StorageError::AclUnverifiable)
    ));
    assert!(matches!(
        storage
            .lock_refresh(&existing, tokio_util::sync::CancellationToken::new())
            .await,
        Err(StorageError::AclUnverifiable)
    ));
    assert_eq!(std::fs::read_dir(dir).unwrap().count(), 0);
}

struct IndexedAcl {
    deny_at: usize,
    calls: std::sync::atomic::AtomicUsize,
}
impl AclProbe for IndexedAcl {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1 == self.deny_at)
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(true)
    }
}

#[test]
fn strict_acl_checks_each_credential_stage() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    FsafePrivateStorage::default().write(&path, b"old").unwrap();
    for deny_at in 1..=3 {
        let probe = IndexedAcl {
            deny_at,
            calls: std::sync::atomic::AtomicUsize::new(0),
        };
        let storage = FsafePrivateStorage::with_acl_probe(Arc::new(probe));
        assert!(matches!(
            storage.write(&path, b"new"),
            Err(StorageError::UnsafeAcl)
        ));
        assert_eq!(std::fs::read(&path).unwrap(), b"old");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
    }
}

#[test]
fn symlink_ancestor_and_leaf_are_refused() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let profile = dir.join("profile");
    std::fs::create_dir(&profile).unwrap();
    std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(profile.join("target"), b"old").unwrap();
    symlink("target", profile.join("token")).unwrap();
    let storage = FsafePrivateStorage::default();
    assert!(matches!(
        storage.write(&profile.join("token"), b"new"),
        Err(StorageError::Symlink)
    ));
    symlink("profile", dir.join("link")).unwrap();
    assert!(matches!(
        storage.read(&dir.join("link").join("target")),
        Err(StorageError::Symlink)
    ));
    assert_eq!(std::fs::read(profile.join("target")).unwrap(), b"old");
}

#[test]
fn exact_size_limit_round_trips() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(tmp.path()).unwrap().join("token");
    let storage = FsafePrivateStorage::default();
    let data = vec![7; MAX_PRIVATE_FILE_BYTES as usize];
    storage.write(&path, &data).unwrap();
    assert_eq!(storage.read(&path).unwrap(), data);
    assert!(matches!(
        storage.write(&path, &vec![0; MAX_PRIVATE_FILE_BYTES as usize + 1]),
        Err(StorageError::TooLarge)
    ));
    assert_eq!(storage.read(&path).unwrap(), data);
}

#[tokio::test]
async fn lock_acl_refusal_preserves_canonical_state() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    let lock = dir.join("token.lock");
    let probe = IndexedAcl {
        deny_at: 2,
        calls: std::sync::atomic::AtomicUsize::new(0),
    };
    let rejected = FsafePrivateStorage::with_acl_probe(Arc::new(probe));
    assert!(matches!(
        rejected
            .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
            .await,
        Err(StorageError::UnsafeAcl)
    ));
    assert!(!lock.exists());
    assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
    let good = FsafePrivateStorage::default();
    drop(
        good.lock_refresh(&path, tokio_util::sync::CancellationToken::new())
            .await
            .unwrap(),
    );
    let probe = IndexedAcl {
        deny_at: 2,
        calls: std::sync::atomic::AtomicUsize::new(0),
    };
    let rejected = FsafePrivateStorage::with_acl_probe(Arc::new(probe));
    assert!(matches!(
        rejected
            .lock_refresh(&path, tokio_util::sync::CancellationToken::new())
            .await,
        Err(StorageError::UnsafeAcl)
    ));
    assert!(lock.exists());
}

#[cfg(target_os = "macos")]
#[test]
fn macos_deny_delete_staging_parent_and_final_acl_split() {
    let home = std::env::var_os("HOME").unwrap();
    let tmp = tempfile::tempdir_in(home).unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let chmod_acl = |path: &std::path::Path| {
        let status = std::process::Command::new("/bin/chmod")
            .arg("+a")
            .arg("everyone deny delete")
            .arg(path)
            .status()
            .unwrap();
        assert!(status.success());
    };
    let remove_acl = |path: &std::path::Path| {
        let status = std::process::Command::new("/bin/chmod")
            .arg("-N")
            .arg(path)
            .status()
            .unwrap();
        assert!(status.success());
    };
    chmod_acl(&base);
    std::fs::create_dir(base.join("existing")).unwrap();
    std::fs::set_permissions(
        base.join("existing"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let child = std::process::Command::new("/bin/sh")
        .arg("-c")
        .arg("umask 0477; exec \"$1\" --exact umask_child --nocapture")
        .arg("umask-test")
        .arg(std::env::current_exe().unwrap())
        .env("NOKO_TEST_UMASK_CHILD_DIR", &base)
        .output()
        .unwrap();
    assert!(
        child.status.success(),
        "{}",
        String::from_utf8_lossy(&child.stderr)
    );
    assert!(String::from_utf8_lossy(&child.stdout).contains("1 passed"));
    let profile = base.join("profile");
    let path = profile.join("token");
    let storage = FsafePrivateStorage::default();
    storage.write(&path, b"secret").unwrap();
    assert_eq!(storage.read(&path).unwrap(), b"secret");
    chmod_acl(&profile);
    assert!(matches!(storage.read(&path), Err(StorageError::UnsafeAcl)));
    remove_acl(&profile);
    chmod_acl(&path);
    assert!(matches!(storage.read(&path), Err(StorageError::UnsafeAcl)));
    remove_acl(&path);
    remove_acl(&base);
}

struct ReplaceStaging {
    base: std::path::PathBuf,
    replacement: std::sync::Mutex<Option<std::path::PathBuf>>,
}
impl noko_google_auth::storage::StorageHooks for ReplaceStaging {
    fn before_staged_directory_open(&self) -> std::io::Result<()> {
        let stage = std::fs::read_dir(&self.base)?
            .map(|entry| entry.unwrap().path())
            .find(|path| {
                path.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with(".noko-dir-")
            })
            .unwrap();
        std::fs::rename(&stage, self.base.join("original-stage"))?;
        std::fs::create_dir(&stage)?;
        std::fs::write(stage.join("sentinel"), b"unchanged")?;
        std::fs::set_permissions(&stage, std::fs::Permissions::from_mode(0o500))?;
        *self.replacement.lock().unwrap() = Some(stage);
        Ok(())
    }
}

#[test]
fn replacement_staging_directory_is_not_modified() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let hook = Arc::new(ReplaceStaging {
        base: base.clone(),
        replacement: std::sync::Mutex::new(None),
    });
    let storage = FsafePrivateStorage::with_hooks(
        Arc::new(noko_google_auth::storage::FsafeAclProbe),
        hook.clone(),
    );
    assert!(matches!(
        storage.write(&base.join("profile/token"), b"secret"),
        Err(StorageError::DirectoryIdentityChanged)
    ));
    let replacement = hook.replacement.lock().unwrap().clone().unwrap();
    assert_eq!(
        std::fs::metadata(&replacement)
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o500
    );
    assert_eq!(
        std::fs::read(replacement.join("sentinel")).unwrap(),
        b"unchanged"
    );
    assert!(!base.join("profile").exists());
    std::fs::set_permissions(replacement, std::fs::Permissions::from_mode(0o700)).unwrap();
}

struct FailStageOpen;
impl noko_google_auth::storage::StorageHooks for FailStageOpen {
    fn before_staged_directory_open(&self) -> std::io::Result<()> {
        Err(std::io::Error::other("injected open failure"))
    }
}

#[test]
fn failed_stage_open_cleans_original_directory() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = FsafePrivateStorage::with_hooks(
        Arc::new(noko_google_auth::storage::FsafeAclProbe),
        Arc::new(FailStageOpen),
    );
    assert!(
        storage
            .write(&base.join("profile/token"), b"secret")
            .is_err()
    );
    assert_eq!(std::fs::read_dir(base).unwrap().count(), 0);
}

#[test]
fn foreign_sticky_parent_refuses_creation() {
    use std::os::unix::fs::MetadataExt;
    let sticky = std::fs::canonicalize("/tmp").unwrap();
    let meta = std::fs::metadata(&sticky).unwrap();
    assert_eq!(meta.mode() & 0o1777, 0o1777);
    assert_ne!(meta.uid(), rustix::process::geteuid().as_raw());
    let target = sticky
        .join(format!("noko-auth-security-{}", uuid::Uuid::new_v4()))
        .join("token");
    assert!(matches!(
        FsafePrivateStorage::default().write(&target, b"secret"),
        Err(StorageError::NotOwner)
    ));
    assert!(!target.parent().unwrap().exists());
}

struct UnverifiableAt {
    at: usize,
    calls: std::sync::atomic::AtomicUsize,
}
impl AclProbe for UnverifiableAt {
    fn has_extended_acl(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        if self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1 == self.at {
            Err(noko_fsafe::FsafeError::Io {
                op: "fgetxattr",
                path: String::new(),
                source: rustix::io::Errno::OPNOTSUPP.into(),
            })
        } else {
            Ok(false)
        }
    }
    fn staging_parent_acl_safe(&self, _: BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(true)
    }
}

#[test]
fn unsupported_acl_at_each_file_stage_preserves_old_credential() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    FsafePrivateStorage::default().write(&path, b"old").unwrap();
    for at in 1..=3 {
        let probe = UnverifiableAt {
            at,
            calls: std::sync::atomic::AtomicUsize::new(0),
        };
        let storage = FsafePrivateStorage::with_acl_probe(Arc::new(probe));
        assert!(matches!(
            storage.write(&path, b"new"),
            Err(StorageError::AclUnverifiable)
        ));
        assert_eq!(std::fs::read(&path).unwrap(), b"old");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
    }
}

#[tokio::test]
async fn competing_refreshes_recheck_and_call_refresh_once() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(tmp.path()).unwrap().join("token");
    let first = FsafePrivateStorage::default();
    let second = FsafePrivateStorage::default();
    first.write(&path, b"0").unwrap();
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let expiry = |data: &[u8]| -> Result<u64, StorageError> {
        std::str::from_utf8(data)
            .unwrap()
            .parse()
            .map_err(|e| StorageError::Io(std::io::Error::other(e)))
    };
    let refresh = |calls: Arc<std::sync::atomic::AtomicUsize>| {
        move |_: Vec<u8>| async move {
            calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            Ok(b"1000".to_vec())
        }
    };
    let a = first.refresh_if_due(
        &path,
        1,
        expiry,
        refresh(calls.clone()),
        tokio_util::sync::CancellationToken::new(),
    );
    let b = second.refresh_if_due(
        &path,
        1,
        expiry,
        refresh(calls.clone()),
        tokio_util::sync::CancellationToken::new(),
    );
    let (a, b) = tokio::join!(a, b);
    assert_eq!(a.unwrap(), b"1000");
    assert_eq!(b.unwrap(), b"1000");
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 1);
}

struct TestTokenCodec(std::sync::atomic::AtomicUsize);
impl noko_google_auth::storage::StoredTokenCodec for TestTokenCodec {
    fn decode(
        &self,
        data: &[u8],
    ) -> Result<(noko_google_auth::SecretString, u64), noko_google_auth::error::AuthError> {
        let text = std::str::from_utf8(data)
            .map_err(|_| noko_google_auth::error::AuthError::AuthRequired)?;
        let (expiry, token) = text
            .split_once(':')
            .ok_or(noko_google_auth::error::AuthError::AuthRequired)?;
        Ok((
            noko_google_auth::SecretString::new(token),
            expiry
                .parse()
                .map_err(|_| noko_google_auth::error::AuthError::AuthRequired)?,
        ))
    }
    fn refresh<'a>(
        &'a self,
        _: Vec<u8>,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<Vec<u8>, noko_google_auth::error::AuthError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(b"1000:fresh".to_vec())
        })
    }
}

#[tokio::test]
async fn concrete_token_providers_respect_refreshability() {
    use noko_google_auth::http_auth::TokenProvider;
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(tmp.path()).unwrap().join("token");
    let storage = Arc::new(FsafePrivateStorage::default());
    storage.write(&path, b"30:old").unwrap();
    let codec = Arc::new(TestTokenCodec(std::sync::atomic::AtomicUsize::new(0)));
    let clock = Arc::new(noko_clock::FakeClock::new(
        chrono::DateTime::from_timestamp(1, 0).unwrap(),
    ));
    let provider = noko_google_auth::storage::StoredTokenProvider::new(
        storage,
        path.clone(),
        codec.clone(),
        clock,
        tokio_util::sync::CancellationToken::new(),
    );
    assert!(provider.refreshable());
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "fresh"
    );
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "fresh"
    );
    assert_eq!(codec.0.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(std::fs::read(path).unwrap(), b"1000:fresh");
    let explicit = noko_google_auth::storage::ExplicitTokenProvider(
        noko_google_auth::SecretString::new("static"),
    );
    assert!(!explicit.refreshable());
    assert_eq!(
        explicit.token(true).await.unwrap().expose_secret(),
        "static"
    );
}

struct GoogleMock {
    requests: std::sync::Mutex<Vec<noko_oauth::TokenRequest>>,
    status: u16,
}
impl noko_oauth::HttpTransport for GoogleMock {
    fn post_form<'a>(
        &'a self,
        request: noko_oauth::TokenRequest,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_oauth::TokenResponse, noko_oauth::OAuthError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.requests.lock().unwrap().push(request);
            Ok(noko_oauth::TokenResponse {
                status: self.status,
                body: if self.status == 200 {
                    br#"{"access_token":"new","expires_in":3600}"#.to_vec()
                } else {
                    br#"{"error":"invalid_grant","error_subtype":"invalid_rapt"}"#.to_vec()
                },
            })
        })
    }
}

#[tokio::test]
async fn google_oauth_refresh_uses_fixed_endpoint_and_preserves_refresh_token() {
    use noko_google_auth::storage::StoredTokenCodec;
    let clock = Arc::new(noko_clock::FakeClock::new(
        chrono::DateTime::from_timestamp(10, 0).unwrap(),
    ));
    let transport = Arc::new(GoogleMock {
        requests: std::sync::Mutex::new(Vec::new()),
        status: 200,
    });
    let codec = noko_google_auth::storage::GoogleOAuthTokenCodec::new(
        "client".into(),
        None,
        transport.clone(),
        clock.clone(),
    )
    .unwrap();
    let result = codec
        .refresh(
            br#"{"access_token":"old","refresh_token":"refresh","expires_at":1}"#.to_vec(),
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .unwrap();
    let (token, expiry) = codec.decode(&result).unwrap();
    assert_eq!(token.expose_secret(), "new");
    assert_eq!(expiry, 3610);
    let stored: serde_json::Value = serde_json::from_slice(&result).unwrap();
    assert_eq!(stored["refresh_token"], "refresh");
    {
        let requests = transport.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].url, "https://oauth2.googleapis.com/token");
        assert!(
            requests[0]
                .form
                .contains(&("grant_type".into(), "refresh_token".into()))
        );
    }
    let failing = Arc::new(GoogleMock {
        requests: std::sync::Mutex::new(Vec::new()),
        status: 400,
    });
    let codec = noko_google_auth::storage::GoogleOAuthTokenCodec::new(
        "client".into(),
        None,
        failing.clone(),
        clock,
    )
    .unwrap();
    assert!(matches!(
        codec
            .refresh(
                br#"{"access_token":"old","refresh_token":"refresh","expires_at":1}"#.to_vec(),
                tokio_util::sync::CancellationToken::new()
            )
            .await,
        Err(noko_google_auth::error::AuthError::AuthRequired)
    ));
    assert_eq!(failing.requests.lock().unwrap().len(), 1);
}
