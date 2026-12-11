use crate::FaultPoint;

/// A filesystem safety failure.
#[derive(Debug, thiserror::Error)]
pub enum FsafeError {
    #[error("symbolic link encountered")]
    Symlink,
    #[error("not a regular file")]
    NotRegular,
    #[error("not a directory")]
    NotDirectory,
    #[error("special file encountered")]
    SpecialFile,
    #[error("invalid path")]
    InvalidPath,
    #[error("filesystem identity changed")]
    IdentityChanged,
    #[error("destination already exists")]
    AlreadyExists,
    #[error("not owned by the current user")]
    NotOwner,
    #[error("permissions are too permissive")]
    PermissiveMode,
    #[error("file has multiple links")]
    HardLinked,
    #[error("file exceeds size limit")]
    TooLarge,
    #[error("directory tree exceeds depth limit")]
    DepthExceeded,
    #[error("operation is unsupported")]
    Unsupported,
    #[error("fault injected at {0:?}: {1}")]
    FaultInjected(FaultPoint, String),
    #[error("{op} failed for {path}: {source}")]
    Io {
        op: &'static str,
        path: String,
        #[source]
        source: std::io::Error,
    },
}

/// File type relevant to the safety policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileKind {
    Regular,
    Directory,
    Symlink,
    Special,
}
/// Stable device and inode identity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Identity {
    pub dev: u64,
    pub ino: u64,
}
/// File metadata used by the policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileInfo {
    pub kind: FileKind,
    pub size: u64,
    pub mode: u32,
    pub uid: u32,
    pub nlink: u64,
    pub identity: Identity,
}
/// Ownership and permission requirements.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OwnerCheck {
    pub want_dir: bool,
    pub require_single_link: bool,
    pub allowed_perm: Option<u32>,
}
/// One relative entry in a tree inventory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TreeEntry {
    pub path: String,
    pub info: FileInfo,
}

/// Metadata including nanosecond modification time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StatInfo {
    pub info: FileInfo,
    pub mtime_ns: i128,
}
/// Requested filesystem durability.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SyncMode {
    #[default]
    StandardFsync,
    FullBarrier,
}
