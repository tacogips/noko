use noko_flock::{LockFile, LockMode};
use noko_fsafe::{
    FsafeError, Identity, PrivateDirOptions, Root, current_euid, ensure_private_dir,
    realpath_longest_prefix,
};
use std::{
    fmt::Write as _,
    io::{Seek, SeekFrom, Write},
    path::Path,
    thread,
    time::{Duration, Instant},
};

/// Errors encountered while acquiring or recording a target lock.
#[derive(Debug, thiserror::Error)]
pub enum TargetLockError {
    #[error("target is locked")]
    TargetLocked,
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

/// An exclusive lock on the inode protecting one canonical ownership root.
pub struct TargetLock {
    lock: LockFile,
    _file: std::fs::File,
}
impl TargetLock {
    /// Acquire the lock and durably write the owner identifier without replacing the inode.
    pub fn acquire(
        tmp: &Path,
        ownership_root: &Path,
        owner: &str,
    ) -> Result<Self, TargetLockError> {
        Self::acquire_with(tmp, ownership_root, owner, |_| {})
    }

    /// `after_lock` observes the lock path between flock and verification.
    fn acquire_with(
        tmp: &Path,
        ownership_root: &Path,
        owner: &str,
        mut after_lock: impl FnMut(&Path),
    ) -> Result<Self, TargetLockError> {
        let tmp = realpath_longest_prefix(tmp)?;
        let ownership_root = realpath_longest_prefix(ownership_root)?;
        let digest = ring::digest::digest(
            &ring::digest::SHA256,
            ownership_root.as_os_str().as_encoded_bytes(),
        );
        let mut hex = String::with_capacity(64);
        for byte in digest.as_ref() {
            let _ = write!(hex, "{byte:02x}");
        }
        let owner_dir = tmp.join(format!("noko-workflow-target-locks-{}", current_euid()));
        let lock_path = owner_dir.join(hex);
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            ensure_private_dir(&owner_dir, &PrivateDirOptions::default())?;
            ensure_private_dir(&lock_path, &PrivateDirOptions::default())?;
            let lock_dir = Root::open(&lock_path, true, None)?;
            let (mut file, info) = lock_dir.open_lock_file(LOCK_FILE, 0o600)?;
            // A link count of zero means the file was unlinked after open: retry.
            if info.nlink != 0 {
                if info.uid != current_euid() || info.mode & 0o077 != 0 || info.nlink != 1 {
                    return Err(FsafeError::PermissiveMode.into());
                }
                let lock = LockFile::from_file(file.try_clone()?);
                while !lock.try_lock(LockMode::Exclusive)? {
                    if Instant::now() >= deadline {
                        return Err(TargetLockError::TargetLocked);
                    }
                    thread::sleep(Duration::from_millis(20));
                }
                after_lock(&lock_path);
                // The lock protects the target only while this inode is still the
                // one other contenders reach through the path.
                if is_bound(&lock_path, info.identity)? {
                    file.set_len(0)?;
                    file.seek(SeekFrom::Start(0))?;
                    file.write_all(owner.as_bytes())?;
                    file.sync_all()?;
                    return Ok(Self { lock, _file: file });
                }
            }
            if Instant::now() >= deadline {
                return Err(TargetLockError::TargetLocked);
            }
        }
    }
}

const LOCK_FILE: &str = "target.lock";

/// Re-resolve the lock path from scratch and compare it with the locked inode.
fn is_bound(lock_path: &Path, locked: Identity) -> Result<bool, TargetLockError> {
    match Root::open(lock_path, true, None).and_then(|dir| dir.stat_at(LOCK_FILE)) {
        Ok(stat) => Ok(stat.info.identity == locked),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(false)
        }
        Err(error) => Err(error.into()),
    }
}
impl Drop for TargetLock {
    fn drop(&mut self) {
        let _ = self.lock.unlock();
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn replaced_after_lock(replace: impl Fn(&Path)) {
        let temp = tempfile::tempdir().expect("tempdir");
        let mut attempts = 0;
        let mut path = None;
        let _held = TargetLock::acquire_with(temp.path(), temp.path(), "owner", |lock_path| {
            attempts += 1;
            path = Some(lock_path.join(LOCK_FILE));
            if attempts == 1 {
                replace(lock_path);
            }
        })
        .expect("acquire");
        assert_eq!(attempts, 2);
        let written = std::fs::read_to_string(path.expect("path")).expect("lock file");
        assert_eq!(written, "owner");
    }

    #[test]
    fn unlinked_lock_file_is_not_treated_as_acquired() {
        replaced_after_lock(|lock_path| {
            std::fs::remove_file(lock_path.join(LOCK_FILE)).expect("unlink");
        });
    }

    #[test]
    fn removed_lock_directory_is_not_treated_as_acquired() {
        replaced_after_lock(|lock_path| {
            std::fs::remove_dir_all(lock_path).expect("remove");
        });
    }
}
