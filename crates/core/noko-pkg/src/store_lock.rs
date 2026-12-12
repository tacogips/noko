//! Persistent package-store lock guards.
use noko_flock::{FlockError, LockFile, LockMode};
#[cfg(unix)]
use noko_fsafe::{FileKind, Identity};
use noko_fsafe::{FsafeError, Root};

const LOCK_NAME: &str = ".packages.lock";

#[derive(Debug, thiserror::Error)]
pub enum StoreLockError {
    #[error("package filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("package lock: {0}")]
    Lock(#[from] FlockError),
    #[error("unsafe or inaccessible package lock: {0}")]
    Unsafe(#[from] std::io::Error),
    #[error("package lock is not a regular file or the directory identity changed")]
    Invalid,
    #[error("read-only package locking is unsupported on this platform")]
    Unsupported,
    #[error("package store lock is already held exclusively")]
    WouldBlock,
}

/// Holds the package-root descriptor and the corresponding advisory lock.
pub struct StoreGuard {
    root: Root,
    _lock: LockFile,
    #[cfg(unix)]
    identity: Identity,
    mode: LockMode,
}

impl StoreGuard {
    /// Acquire shared access without creating or modifying the persistent lock.
    #[cfg(unix)]
    pub fn shared(root: Root) -> Result<Self, StoreLockError> {
        Self::existing(root, LockMode::Shared)
    }

    #[cfg(not(unix))]
    pub fn shared(_root: Root) -> Result<Self, StoreLockError> {
        Err(StoreLockError::Unsupported)
    }

    /// Attempt shared access without waiting for an exclusive owner.
    #[cfg(unix)]
    pub fn try_shared(root: Root) -> Result<Self, StoreLockError> {
        use rustix::fs::{self, Mode, OFlags};
        let directory = pinned_directory(&root)?;
        require_exact_name(&root)?;
        let file = fs::openat(
            &directory,
            LOCK_NAME,
            OFlags::RDONLY | LOCK_FLAGS,
            Mode::empty(),
        )
        .map_err(std::io::Error::from)?;
        Self::acquire_inner(root, file.into(), LockMode::Shared, true)
    }

    #[cfg(not(unix))]
    pub fn try_shared(_root: Root) -> Result<Self, StoreLockError> {
        Err(StoreLockError::Unsupported)
    }

    /// Acquire exclusive access without creating or modifying the persistent lock.
    #[cfg(unix)]
    pub fn exclusive_existing(root: Root) -> Result<Self, StoreLockError> {
        Self::existing(root, LockMode::Exclusive)
    }

    #[cfg(not(unix))]
    pub fn exclusive_existing(_root: Root) -> Result<Self, StoreLockError> {
        Err(StoreLockError::Unsupported)
    }

    /// Acquire exclusive access, creating the persistent lock if necessary.
    #[cfg(unix)]
    pub fn exclusive(root: Root) -> Result<Self, StoreLockError> {
        root.require_identity()?;
        match root.stat_at(LOCK_NAME) {
            Ok(_) => require_exact_name(&root)?,
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            }
            Err(error) => return Err(error.into()),
        }
        let (file, _) = root.open_lock_file(LOCK_NAME, 0o600)?;
        Self::acquire(root, file, LockMode::Exclusive)
    }

    #[cfg(not(unix))]
    pub fn exclusive(_root: Root) -> Result<Self, StoreLockError> {
        Err(StoreLockError::Unsupported)
    }

    #[cfg(unix)]
    fn existing(root: Root, mode: LockMode) -> Result<Self, StoreLockError> {
        use rustix::fs::{self, Mode, OFlags};
        let directory = pinned_directory(&root)?;
        require_exact_name(&root)?;
        let file = fs::openat(
            &directory,
            LOCK_NAME,
            OFlags::RDONLY | LOCK_FLAGS,
            Mode::empty(),
        )
        .map_err(std::io::Error::from)?;
        Self::acquire(root, file.into(), mode)
    }

    #[cfg(unix)]
    fn acquire(root: Root, file: std::fs::File, mode: LockMode) -> Result<Self, StoreLockError> {
        Self::acquire_inner(root, file, mode, false)
    }

    #[cfg(unix)]
    fn acquire_inner(
        root: Root,
        file: std::fs::File,
        mode: LockMode,
        nonblocking: bool,
    ) -> Result<Self, StoreLockError> {
        use std::os::unix::fs::MetadataExt;
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.nlink() != 1 {
            return Err(StoreLockError::Invalid);
        }
        let identity = Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        let lock = LockFile::from_file(file);
        if nonblocking {
            if !lock.try_lock(mode)? {
                return Err(StoreLockError::WouldBlock);
            }
        } else {
            lock.lock(mode)?;
        }
        let guard = Self {
            root,
            _lock: lock,
            identity,
            mode,
        };
        guard.require_current_lock()?;
        Ok(guard)
    }

    /// Verify that the pinned root still names the admitted lock inode.
    #[cfg(unix)]
    pub fn require_current_lock(&self) -> Result<(), StoreLockError> {
        self.root.require_identity()?;
        let info = self.root.stat_at(LOCK_NAME)?.info;
        if info.kind != FileKind::Regular || info.nlink != 1 || info.identity != self.identity {
            return Err(StoreLockError::Invalid);
        }
        require_exact_name(&self.root)
    }

    #[cfg(not(unix))]
    pub fn require_current_lock(&self) -> Result<(), StoreLockError> {
        Err(StoreLockError::Unsupported)
    }

    /// Device and inode of the persistent file held by this guard.
    #[cfg(unix)]
    #[must_use]
    pub fn lock_identity(&self) -> Identity {
        self.identity
    }

    /// Verify that the guard owns an exclusive lock.
    pub fn require_exclusive(&self) -> Result<(), StoreLockError> {
        match self.mode {
            LockMode::Exclusive => Ok(()),
            LockMode::Shared => Err(StoreLockError::Invalid),
        }
    }

    /// Access the pinned root while the lock remains held.
    pub fn root(&self) -> &Root {
        &self.root
    }

    /// Check for a pending package transaction while holding the store lock.
    pub fn has_pending_journal(&self) -> Result<bool, StoreLockError> {
        self.require_current_lock()?;
        match self.root.stat_at(crate::pkgtxn::JOURNAL_NAME) {
            Ok(_) => Ok(true),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                Ok(false)
            }
            Err(error) => Err(error.into()),
        }
    }

    /// Run a consumer while retaining the guard through the callback.
    pub fn with_locked<T>(&self, consumer: impl FnOnce(&Root) -> T) -> T {
        consumer(&self.root)
    }
}

#[cfg(unix)]
const LOCK_FLAGS: rustix::fs::OFlags = rustix::fs::OFlags::NOFOLLOW
    .union(rustix::fs::OFlags::NONBLOCK)
    .union(rustix::fs::OFlags::CLOEXEC);

#[cfg(unix)]
pub(crate) fn pinned_directory(root: &Root) -> Result<std::os::fd::OwnedFd, StoreLockError> {
    use rustix::fs::{self, FileType, Mode, OFlags};

    root.require_identity()?;
    let directory = fs::open(
        root.stable_path()?,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(std::io::Error::from)?;
    let stat = fs::fstat(&directory).map_err(std::io::Error::from)?;
    let identity = root.identity();
    if stat.st_dev as u64 != identity.dev
        || stat.st_ino as u64 != identity.ino
        || FileType::from_raw_mode(stat.st_mode) != FileType::Directory
    {
        return Err(StoreLockError::Invalid);
    }
    Ok(directory)
}

#[cfg(unix)]
fn require_exact_name(root: &Root) -> Result<(), StoreLockError> {
    if root.names_at("")?.iter().all(|entry| entry != LOCK_NAME) {
        return Err(StoreLockError::Invalid);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn try_shared_reports_contention() {
        let dir = tempfile::tempdir().unwrap();
        let root = || Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let exclusive = StoreGuard::exclusive(root()).unwrap();
        assert!(matches!(
            StoreGuard::try_shared(root()),
            Err(StoreLockError::WouldBlock)
        ));
        drop(exclusive);
        let shared = StoreGuard::try_shared(root()).unwrap();
        assert!(!shared.has_pending_journal().unwrap());
        std::fs::write(dir.path().join(crate::pkgtxn::JOURNAL_NAME), b"pending").unwrap();
        assert!(shared.has_pending_journal().unwrap());
        std::fs::remove_file(dir.path().join(crate::pkgtxn::JOURNAL_NAME)).unwrap();
        assert!(!shared.has_pending_journal().unwrap());
    }

    #[test]
    fn rejects_replaced_opened_inode_for_both_modes() {
        for mode in [LockMode::Shared, LockMode::Exclusive] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join(LOCK_NAME);
            std::fs::write(&path, b"").unwrap();
            let file = std::fs::File::open(&path).unwrap();
            std::fs::rename(&path, dir.path().join("old-lock")).unwrap();
            std::fs::write(&path, b"").unwrap();
            let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
            assert!(StoreGuard::acquire(root, file, mode).is_err());
        }
    }

    #[test]
    fn current_locks_and_modes_are_checked() {
        let dir = tempfile::tempdir().unwrap();
        let root = || Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let exclusive = StoreGuard::exclusive(root()).unwrap();
        exclusive.require_current_lock().unwrap();
        exclusive.require_exclusive().unwrap();
        drop(exclusive);
        let shared = StoreGuard::shared(root()).unwrap();
        shared.require_current_lock().unwrap();
        assert!(shared.require_exclusive().is_err());
        std::fs::rename(dir.path().join(LOCK_NAME), dir.path().join("old-lock")).unwrap();
        std::fs::write(dir.path().join(LOCK_NAME), b"").unwrap();
        assert!(shared.require_current_lock().is_err());
    }
}
