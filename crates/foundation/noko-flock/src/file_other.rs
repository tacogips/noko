use crate::{FlockError, LockMode, registry::FileId};
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;
/// Unsupported-platform lock file stub.
#[derive(Debug)]
pub struct LockFile;
impl LockFile {
    /// Open a lock file.
    pub fn open(_: &Path) -> Result<Self, FlockError> {
        Err(FlockError::Unsupported)
    }
    pub(crate) fn identity(&self) -> Result<FileId, FlockError> {
        Err(FlockError::Unsupported)
    }
    pub(crate) fn path_identity(_: &Path) -> Result<Option<FileId>, FlockError> {
        Err(FlockError::Unsupported)
    }
    /// Wrap an existing file.
    pub fn from_file(_: std::fs::File) -> Self {
        Self
    }
    /// Lock the file.
    pub fn lock(&self, _: LockMode) -> Result<(), FlockError> {
        Err(FlockError::Unsupported)
    }
    /// Attempt a nonblocking lock.
    pub fn try_lock(&self, _: LockMode) -> Result<bool, FlockError> {
        Err(FlockError::Unsupported)
    }
    /// Acquire a lock asynchronously.
    pub async fn lock_async(
        &self,
        _: LockMode,
        _: Duration,
        _: CancellationToken,
    ) -> Result<(), FlockError> {
        Err(FlockError::Unsupported)
    }
    /// Unlock the file.
    pub fn unlock(&self) -> Result<(), FlockError> {
        Err(FlockError::Unsupported)
    }
}
