use crate::SqlitexError;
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

pub type AfterOpen = Arc<dyn Fn(&rusqlite::Connection) -> Result<(), SqlitexError> + Send + Sync>;
#[derive(Clone)]
pub struct SqliteOptions {
    pub enable_wal: bool,
    pub enable_foreign_keys: bool,
    pub busy_timeout: Duration,
    pub wait_for_locks: bool,
    pub require_jsonb: bool,
    pub require_fts5: bool,
    pub incremental_auto_vacuum_for_new_file: bool,
    pub nofollow: bool,
    pub max_supported_version: Option<u32>,
    pub after_open: Option<AfterOpen>,
}
impl Default for SqliteOptions {
    fn default() -> Self {
        Self {
            enable_wal: true,
            enable_foreign_keys: true,
            busy_timeout: Duration::from_secs(5),
            wait_for_locks: true,
            require_jsonb: true,
            require_fts5: true,
            incremental_auto_vacuum_for_new_file: true,
            nofollow: true,
            max_supported_version: None,
            after_open: None,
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
