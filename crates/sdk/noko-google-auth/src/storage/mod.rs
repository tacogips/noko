//! Private credential storage primitives.

use std::io::{self, Read};

/// Maximum permitted credential payload, in bytes.
pub const MAX_PRIVATE_FILE_BYTES: u64 = 1_048_576;

/// Hooks for exercising filesystem failure handling.
pub trait StorageHooks: Send + Sync {
    /// Called before setting the permissions of a temporary credential.
    fn before_credential_fchmod(&self) -> io::Result<()> {
        Ok(())
    }
    /// Called after creating a staged directory and before opening it.
    fn before_staged_directory_open(&self) -> io::Result<()> {
        Ok(())
    }
    /// Called after credential metadata and ACL validation, before reading.
    fn after_credential_validation(&self) -> io::Result<()> {
        Ok(())
    }
    /// Observe the descriptor after a bounded credential read.
    fn after_credential_read(&self, _file: &std::fs::File) -> io::Result<()> {
        Ok(())
    }
    /// Called after writing a staged credential and before identity recheck.
    fn before_credential_publish(&self) -> io::Result<()> {
        Ok(())
    }
    /// Called before publishing a newly staged persistent lock.
    fn before_lock_publish(&self) -> io::Result<()> {
        Ok(())
    }
}

/// Default hooks that do not inject failures.
#[derive(Default)]
pub struct NoopStorageHooks;
impl StorageHooks for NoopStorageHooks {}

/// Descriptor-based ACL inspection, injectable for security regression tests.
#[cfg(unix)]
pub trait AclProbe: Send + Sync {
    /// Determine whether a descriptor has any extended ACL.
    fn has_extended_acl(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError>;

    /// Determine whether a directory may safely contain a staging directory.
    fn staging_parent_acl_safe(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError>;
}

/// ACL inspection backed by the filesystem safety crate.
#[cfg(unix)]
#[derive(Debug, Default, Clone, Copy)]
pub struct FsafeAclProbe;

#[cfg(unix)]
impl AclProbe for FsafeAclProbe {
    fn has_extended_acl(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        noko_fsafe::has_extended_acl(fd)
    }

    fn staging_parent_acl_safe(
        &self,
        fd: std::os::fd::BorrowedFd<'_>,
    ) -> Result<bool, noko_fsafe::FsafeError> {
        noko_fsafe::staging_parent_acl_safe(fd)
    }
}

/// Read at most one byte beyond the credential limit, even if the file grows.
pub fn read_bounded(reader: impl Read) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    reader
        .take(MAX_PRIVATE_FILE_BYTES + 1)
        .read_to_end(&mut data)?;
    if data.len() as u64 > MAX_PRIVATE_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "credential exceeds size limit",
        ));
    }
    Ok(data)
}

/// Private storage operation failed.
#[derive(Debug, thiserror::Error)]
pub enum StorageError {
    #[error("invalid credential path")]
    InvalidPath,
    #[error("credential directory changed")]
    DirectoryIdentityChanged,
    #[error("credential permissions are too permissive")]
    PermissiveMode,
    #[error("credential has a symbolic link")]
    Symlink,
    #[error("credential is not owned by the current user")]
    NotOwner,
    #[error("credential has an extended ACL")]
    UnsafeAcl,
    #[error("credential ACL could not be verified")]
    AclUnverifiable,
    #[error("credential exceeds size limit")]
    TooLarge,
    #[error("credential not found")]
    NotFound,
    #[error("credential recovery is required")]
    RecoveryRequired,
    #[error("credential storage I/O failed: {0}")]
    Io(#[from] io::Error),
}

/// Operations on private credentials.
pub trait PrivateStorage {
    /// Read a private credential.
    fn read(&self, path: &std::path::Path) -> Result<Vec<u8>, StorageError>;
    /// Atomically replace a private credential.
    fn write(&self, path: &std::path::Path, data: &[u8]) -> Result<(), StorageError>;
    /// Delete a private credential.
    fn delete(&self, path: &std::path::Path) -> Result<(), StorageError>;
    /// Check whether a private credential exists.
    fn exists(&self, path: &std::path::Path) -> Result<bool, StorageError> {
        match self.read(path) {
            Ok(_) => Ok(true),
            Err(StorageError::NotFound) => Ok(false),
            Err(error) => Err(error),
        }
    }
}

#[cfg(unix)]
mod unix;
#[cfg(unix)]
pub use unix::{FsafePrivateStorage, RefreshLock};
#[cfg(unix)]
mod provider;
#[cfg(unix)]
pub use provider::{
    ExplicitTokenProvider, GoogleOAuthTokenCodec, ProviderSelection, StoredTokenCodec,
    StoredTokenProvider, select_provider,
};
