//! Filesystem safety primitives and lexical policy checks.
#[cfg(unix)]
mod acl;
mod error;
mod hooks;
mod path;
#[cfg(unix)]
mod private;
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

pub use error::{FileInfo, FileKind, FsafeError, Identity, OwnerCheck, TreeEntry};
pub use hooks::{FaultHooks, FaultPoint, NoopHooks};
pub use path::{
    check_owner_policy, clean_lexical, has_parent_component, split_leaf, split_rel, trim_root,
    valid_component, valid_rel,
};

#[cfg(not(unix))]
mod sys_other;
#[cfg(not(unix))]
pub use sys_other::{
    Container, PrivateDirOptions, Root, ensure_private_dir, read_private, write_private,
};
