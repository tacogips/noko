pub use super::header::HeaderAdmission;
use super::{Connection, SqlitexError};
use std::{sync::Arc, time::Duration};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenMode {
    ReadOnly,
    StrictReadOnly,
    StrictReadOnlyImmutableFallback,
    ImmutableReadOnly,
    ReadWriteCreate,
    ReadWriteExisting,
}

pub type AfterOpen = Arc<dyn Fn(&Connection) -> Result<(), SqlitexError> + Send + Sync>;
#[derive(Clone)]
pub struct SqliteOptions {
    pub enable_wal: bool,
    pub enable_foreign_keys: bool,
    pub busy_timeout: Duration,
    pub wait_for_locks: bool,
    pub require_jsonb: bool,
    /// Retained for compatibility; Turso does not support incremental auto-vacuum.
    pub incremental_auto_vacuum_for_new_file: bool,
    pub nofollow: bool,
    pub max_supported_version: Option<u32>,
    pub after_open: Option<AfterOpen>,
    pub multiprocess_wal: bool,
    pub enable_vacuum: bool,
    pub enable_attach: bool,
    /// Writable-open admission of an existing non-empty file's header, run
    /// inside the per-inode open gate before Turso opens (and possibly
    /// mutates) the file. See `header.rs`. `None` admits every file.
    pub header_admission: Option<HeaderAdmission>,
}
impl Default for SqliteOptions {
    fn default() -> Self {
        Self {
            enable_wal: true,
            enable_foreign_keys: true,
            busy_timeout: Duration::from_secs(5),
            wait_for_locks: true,
            require_jsonb: true,
            incremental_auto_vacuum_for_new_file: true,
            nofollow: true,
            max_supported_version: None,
            after_open: None,
            multiprocess_wal: true,
            enable_vacuum: false,
            enable_attach: false,
            header_admission: None,
        }
    }
}
impl SqliteOptions {
    pub fn writable_default() -> Self {
        Self::default()
    }
    pub fn writable_runtime_store_default() -> Self {
        Self::default()
    }
    pub fn read_only_default() -> Self {
        Self {
            enable_wal: false,
            incremental_auto_vacuum_for_new_file: false,
            ..Self::default()
        }
    }
}
