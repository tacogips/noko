use crate::{FaultHooks, FsafeError, Identity, OwnerCheck, TreeEntry};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
/// Unsupported descriptor-pinned filesystem root on this platform.
pub struct Root {
    _private: (),
}
impl Root {
    /// Open a root.
    pub fn open(_: &Path, _: bool, _: Option<Arc<dyn FaultHooks>>) -> Result<Self, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Identity is unavailable on this platform.
    #[must_use]
    pub fn identity(&self) -> Identity {
        Identity { dev: 0, ino: 0 }
    }
    /// Verify identity.
    pub fn require_identity(&self) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Resolve the root path.
    pub fn stable_path(&self) -> Result<PathBuf, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Open a descendant directory.
    pub fn open_dir(&self, _: &str) -> Result<Self, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Read a file.
    pub fn read_file(&self, _: &str, _: u64) -> Result<Vec<u8>, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Read a file after descriptor-based policy checks.
    pub fn read_file_checked(
        &self,
        _: &str,
        _: u64,
        _: &OwnerCheck,
    ) -> Result<Vec<u8>, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Remove a file relative to the pinned root.
    pub fn remove_file(&self, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Write a file.
    pub fn write_atomic(&self, _: &str, _: &[u8], _: u32) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Exclusively rename an entry.
    pub fn rename_exclusive(&self, _: &str, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Open a lock file.
    pub fn open_lock_file(
        &self,
        _: &str,
        _: u32,
    ) -> Result<(std::fs::File, crate::FileInfo), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Inspect an entry.
    pub fn stat_at(&self, _: &str) -> Result<crate::StatInfo, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// List directory names.
    pub fn names_at(&self, _: &str) -> Result<Vec<String>, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Create a directory.
    pub fn mkdir_at(&self, _: &str, _: u32) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Unlink an entry.
    pub fn unlink_at(&self, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Rename an entry.
    pub fn rename_at(&self, _: &str, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Sync a directory.
    pub fn sync_dir(&self, _: crate::SyncMode) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Sync a tree.
    pub fn sync_tree(&self, _: &str, _: crate::SyncMode) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Copy a tree.
    pub fn copy_tree(&self, _: &str, _: &Root, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Seal a tree for execution.
    pub fn seal_execution_readonly(&self, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Remove a sealed tree.
    pub fn remove_sealed_tree(&self, _: &str) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Inventory the tree.
    pub fn inventory(&self) -> Result<Vec<TreeEntry>, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Remove tree contents.
    pub fn remove_tree_contents(&self) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Seal tree read-only.
    pub fn seal_readonly(&self) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
}
/// Permitted root-owned symbolic link paths.
#[derive(Debug, Clone, Default)]
pub struct PrivateDirOptions {
    pub allow_root_owned_symlinks: Vec<PathBuf>,
}
/// Ensure an owner-only directory.
pub fn ensure_private_dir(_: &Path, _: &PrivateDirOptions) -> Result<(), FsafeError> {
    Err(FsafeError::Unsupported)
}
/// Write an owner-only file.
pub fn write_private(_: &Path, _: &[u8]) -> Result<(), FsafeError> {
    Err(FsafeError::Unsupported)
}
/// Read an owner-only file.
pub fn read_private(_: &Path, _: u64, _: &OwnerCheck) -> Result<Vec<u8>, FsafeError> {
    Err(FsafeError::Unsupported)
}
/// Unsupported temporary container.
pub struct Container {
    _private: (),
}
impl Container {
    /// Create a container.
    pub fn create(_: &Path, _: &str) -> Result<Self, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Open a container.
    pub fn open(_: &Path, _: &str) -> Result<Self, FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Return the container root.
    pub fn root(&self) -> &Root {
        unreachable!("unsupported platform cannot create a container")
    }
    /// Return the container path.
    pub fn path(&self) -> &Path {
        unreachable!("unsupported platform cannot create a container")
    }
    /// Verify identity.
    pub fn require_identity(&self) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
    /// Destroy the container.
    pub fn destroy(self) -> Result<(), FsafeError> {
        Err(FsafeError::Unsupported)
    }
}
