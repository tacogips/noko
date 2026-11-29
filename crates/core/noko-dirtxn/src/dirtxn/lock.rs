use noko_flock::{LockFile, LockMode};
use noko_fsafe::{
    PrivateDirOptions, Root, current_euid, ensure_private_dir, realpath_longest_prefix,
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
        ensure_private_dir(&owner_dir, &PrivateDirOptions::default())?;
        let lock_path = owner_dir.join(hex);
        ensure_private_dir(&lock_path, &PrivateDirOptions::default())?;
        let lock_dir = Root::open(&lock_path, true, None)?;
        let (mut file, info) = lock_dir.open_lock_file("target.lock", 0o600)?;
        if info.uid != current_euid() || info.mode & 0o077 != 0 || info.nlink != 1 {
            return Err(noko_fsafe::FsafeError::PermissiveMode.into());
        }
        let lock = LockFile::from_file(file.try_clone()?);
        let deadline = Instant::now() + Duration::from_secs(5);
        while !lock.try_lock(LockMode::Exclusive)? {
            if Instant::now() >= deadline {
                return Err(TargetLockError::TargetLocked);
            }
            thread::sleep(Duration::from_millis(20));
        }
        file.set_len(0)?;
        file.seek(SeekFrom::Start(0))?;
        file.write_all(owner.as_bytes())?;
        file.sync_all()?;
        Ok(Self { lock, _file: file })
    }
}
impl Drop for TargetLock {
    fn drop(&mut self) {
        let _ = self.lock.unlock();
    }
}
