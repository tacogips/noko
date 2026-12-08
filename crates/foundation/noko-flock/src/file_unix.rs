use crate::{FlockError, LockMode, registry::FileId};
use rustix::{
    fs::{self, FlockOperation, Mode, OFlags},
    io::Errno,
};
use std::{
    os::fd::{BorrowedFd, OwnedFd},
    path::Path,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

// `Stat` field widths and signedness differ between supported Unix platforms.
#[allow(clippy::unnecessary_cast)]
fn file_id(stat: &fs::Stat) -> FileId {
    (stat.st_dev as u64, stat.st_ino as u64)
}

/// An owned file descriptor used for advisory locking.
#[derive(Debug)]
pub struct LockFile {
    fd: OwnedFd,
}
impl LockFile {
    /// Open or create a lock file.
    pub fn open(path: &Path) -> Result<Self, FlockError> {
        let fd = fs::open(
            path,
            OFlags::CREATE | OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(std::io::Error::from)?;
        Ok(Self { fd })
    }
    /// Open a lock file relative to an already opened directory.
    pub fn open_at(dir_fd: BorrowedFd<'_>, name: &str) -> Result<Self, FlockError> {
        let fd = fs::openat(
            dir_fd,
            name,
            OFlags::CREATE | OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(std::io::Error::from)?;
        Ok(Self { fd })
    }
    /// Use an existing file as a lock file.
    pub fn from_file(file: std::fs::File) -> Self {
        Self { fd: file.into() }
    }
    /// Device and inode of the open file.
    pub(crate) fn identity(&self) -> Result<FileId, FlockError> {
        let stat = fs::fstat(&self.fd).map_err(std::io::Error::from)?;
        Ok(file_id(&stat))
    }
    /// Device and inode currently named by `path`, without following a leaf symlink.
    pub(crate) fn path_identity(path: &Path) -> Result<Option<FileId>, FlockError> {
        match fs::lstat(path) {
            Ok(stat) => Ok(Some(file_id(&stat))),
            Err(Errno::NOENT) => Ok(None),
            Err(error) => Err(std::io::Error::from(error).into()),
        }
    }
    fn operation(&self, op: FlockOperation) -> Result<bool, FlockError> {
        loop {
            match fs::flock(&self.fd, op) {
                Ok(()) => return Ok(true),
                Err(Errno::INTR) => continue,
                Err(Errno::AGAIN) => return Ok(false),
                Err(e) => return Err(std::io::Error::from(e).into()),
            }
        }
    }
    /// Wait for the requested lock.
    pub fn lock(&self, mode: LockMode) -> Result<(), FlockError> {
        let op = match mode {
            LockMode::Exclusive => FlockOperation::LockExclusive,
            LockMode::Shared => FlockOperation::LockShared,
        };
        if self.operation(op)? {
            Ok(())
        } else {
            Err(FlockError::WouldBlock)
        }
    }
    /// Attempt to acquire the requested lock without waiting.
    pub fn try_lock(&self, mode: LockMode) -> Result<bool, FlockError> {
        self.operation(match mode {
            LockMode::Exclusive => FlockOperation::NonBlockingLockExclusive,
            LockMode::Shared => FlockOperation::NonBlockingLockShared,
        })
    }
    /// Poll for a lock until it is acquired or cancelled.
    pub async fn lock_async(
        &self,
        mode: LockMode,
        poll_interval: Duration,
        cancel: CancellationToken,
    ) -> Result<(), FlockError> {
        loop {
            if cancel.is_cancelled() {
                return Err(FlockError::Cancelled);
            }
            if self.try_lock(mode)? {
                return Ok(());
            }
            tokio::select! { _ = cancel.cancelled() => return Err(FlockError::Cancelled), _ = tokio::time::sleep(poll_interval) => {} }
        }
    }
    /// Release the lock.
    pub fn unlock(&self) -> Result<(), FlockError> {
        self.operation(FlockOperation::Unlock).map(|_| ())
    }
}
