#![cfg(unix)]
use noko_google_auth::storage::{
    FsafeAclProbe, FsafePrivateStorage, MAX_PRIVATE_FILE_BYTES, PrivateStorage, StorageError,
    StorageHooks,
};
use std::{io::Write, os::unix::fs::PermissionsExt, path::PathBuf, sync::Arc};

struct GrowAfterStat {
    path: PathBuf,
    consumed: std::sync::atomic::AtomicU64,
}
impl StorageHooks for GrowAfterStat {
    fn after_credential_validation(&self) -> std::io::Result<()> {
        std::fs::OpenOptions::new()
            .append(true)
            .open(&self.path)?
            .write_all(b"extra")
    }
    fn after_credential_read(&self, file: &std::fs::File) -> std::io::Result<()> {
        use std::io::Seek;
        self.consumed.store(
            file.try_clone()?.stream_position()?,
            std::sync::atomic::Ordering::SeqCst,
        );
        Ok(())
    }
}

#[test]
fn post_fstat_growth_is_rejected() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = std::fs::canonicalize(tmp.path()).unwrap().join("token");
    FsafePrivateStorage::default()
        .write(&path, &vec![7; MAX_PRIVATE_FILE_BYTES as usize])
        .unwrap();
    let hook = Arc::new(GrowAfterStat {
        path: path.clone(),
        consumed: std::sync::atomic::AtomicU64::new(0),
    });
    let storage = FsafePrivateStorage::with_hooks(Arc::new(FsafeAclProbe), hook.clone());
    assert!(matches!(storage.read(&path), Err(StorageError::TooLarge)));
    assert_eq!(
        std::fs::metadata(path).unwrap().len(),
        MAX_PRIVATE_FILE_BYTES + 5
    );
    assert_eq!(
        hook.consumed.load(std::sync::atomic::Ordering::SeqCst),
        MAX_PRIVATE_FILE_BYTES + 1
    );
}

struct SwapDirectory {
    profile: PathBuf,
    moved: PathBuf,
}
impl StorageHooks for SwapDirectory {
    fn before_credential_publish(&self) -> std::io::Result<()> {
        std::fs::rename(&self.profile, &self.moved)?;
        std::fs::create_dir(&self.profile)?;
        std::fs::set_permissions(&self.profile, std::fs::Permissions::from_mode(0o700))?;
        Ok(())
    }
}

#[test]
fn ordinary_write_refuses_directory_swap_before_publication() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let profile = base.join("profile");
    std::fs::create_dir(&profile).unwrap();
    std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = profile.join("token");
    FsafePrivateStorage::default().write(&path, b"old").unwrap();
    let moved = base.join("moved");
    let hook = SwapDirectory {
        profile,
        moved: moved.clone(),
    };
    let storage = FsafePrivateStorage::with_hooks(Arc::new(FsafeAclProbe), Arc::new(hook));
    assert!(matches!(
        storage.write(&path, b"new"),
        Err(StorageError::DirectoryIdentityChanged)
    ));
    assert!(!path.exists());
    assert_eq!(std::fs::read(moved.join("token")).unwrap(), b"old");
}

struct UnsafeParent;
impl noko_google_auth::storage::AclProbe for UnsafeParent {
    fn has_extended_acl(
        &self,
        _: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(false)
    }
    fn staging_parent_acl_safe(
        &self,
        _: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        Ok(false)
    }
}

#[test]
fn unsafe_staging_parent_acl_prevents_mkdir() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = FsafePrivateStorage::with_acl_probe(Arc::new(UnsafeParent));
    assert!(matches!(
        storage.write(&base.join("profile/token"), b"secret"),
        Err(StorageError::UnsafeAcl)
    ));
    assert_eq!(std::fs::read_dir(base).unwrap().count(), 0);
}

struct SwapBeforeLock {
    profile: PathBuf,
    moved: PathBuf,
}
impl StorageHooks for SwapBeforeLock {
    fn before_lock_publish(&self) -> std::io::Result<()> {
        std::fs::rename(&self.profile, &self.moved)?;
        std::fs::create_dir(&self.profile)?;
        std::fs::set_permissions(&self.profile, std::fs::Permissions::from_mode(0o700))?;
        Ok(())
    }
}

#[tokio::test]
async fn lock_initialization_refuses_ancestor_swap() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let profile = base.join("profile");
    std::fs::create_dir(&profile).unwrap();
    std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
    let moved = base.join("moved");
    let storage = FsafePrivateStorage::with_hooks(
        Arc::new(FsafeAclProbe),
        Arc::new(SwapBeforeLock {
            profile: profile.clone(),
            moved: moved.clone(),
        }),
    );
    assert!(matches!(
        storage
            .lock_refresh(
                &profile.join("token"),
                tokio_util::sync::CancellationToken::new()
            )
            .await,
        Err(StorageError::DirectoryIdentityChanged)
    ));
    assert_eq!(std::fs::read_dir(profile).unwrap().count(), 0);
    assert_eq!(std::fs::read_dir(moved).unwrap().count(), 0);
}

#[cfg(target_os = "macos")]
#[test]
fn live_macos_unsafe_staging_acls_prevent_creation() {
    for acl in [
        "everyone allow list",
        "everyone deny delete,directory_inherit",
        "everyone deny delete,file_inherit",
        "everyone deny add_file",
        "everyone deny delete_child",
    ] {
        let tmp = tempfile::tempdir().unwrap();
        std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let output = std::process::Command::new("/bin/chmod")
            .args(["+a", acl])
            .arg(&base)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{acl}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result = FsafePrivateStorage::default().write(&base.join("profile/token"), b"secret");
        let cleanup = std::process::Command::new("/bin/chmod")
            .arg("-N")
            .arg(&base)
            .output()
            .unwrap();
        assert!(
            cleanup.status.success(),
            "{acl}: {}",
            String::from_utf8_lossy(&cleanup.stderr)
        );
        assert!(
            matches!(result, Err(StorageError::UnsafeAcl)),
            "{acl}: {result:?}"
        );
        assert_eq!(std::fs::read_dir(&base).unwrap().count(), 0, "{acl}");
    }
}
