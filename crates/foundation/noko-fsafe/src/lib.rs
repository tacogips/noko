//! Filesystem safety primitives and lexical policy checks.
#[cfg(unix)]
mod acl;
mod error;

/// Most directory levels a recursive tree operation descends below the directory it starts
/// at. Deeper trees fail with [`FsafeError::DepthExceeded`]; the limit bounds the number of
/// descriptors a walk holds open.
pub const MAX_DIRECTORY_DEPTH: usize = 128;

/// Whether container creation reached the filesystem mutation boundary.
#[derive(Debug)]
pub enum ContainerCreateError {
    /// No creation syscall was attempted.
    NoCreate(FsafeError),
    /// Creation was attempted and its outcome is not proven safe.
    Uncertain(FsafeError),
}

mod hooks;
#[cfg(unix)]
mod identity_read;
#[cfg(unix)]
mod ops;
mod path;
#[cfg(unix)]
pub mod shared_wal;
#[cfg(not(unix))]
#[path = "shared_wal_other.rs"]
pub mod shared_wal;
#[cfg(unix)]
mod private;
#[cfg(unix)]
mod publication;
#[cfg(unix)]
pub use private::{PrivateDirOptions, ensure_private_dir, read_private, write_private};
#[cfg(unix)]
mod root;
#[cfg(unix)]
mod sys_unix;
#[cfg(unix)]
pub use sys_unix::{has_extended_acl, staging_parent_acl_safe};
#[cfg(unix)]
mod tree;
#[cfg(unix)]
pub use root::Root;
#[cfg(unix)]
pub use tree::Container;

pub use error::{
    FileInfo, FileKind, FsafeError, Identity, OwnerCheck, StatInfo, SyncMode, TreeEntry,
};
pub use hooks::{FaultHooks, FaultPoint, NoopHooks};
pub use path::{
    check_owner_policy, clean_lexical, current_euid, has_parent_component, realpath_longest_prefix,
    split_leaf, split_rel, standardize_path, trim_root, valid_component, valid_rel,
};

#[cfg(not(unix))]
mod sys_other;
#[cfg(not(unix))]
pub use sys_other::{
    Container, PrivateDirOptions, Root, ensure_private_dir, read_private, write_private,
};
