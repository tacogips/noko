//! Shared Turso database handles for the memory and key-value stores.
use noko_sqlitex::turso::{Connection, Database, OpenMode, SqliteOptions, SqlitexError};
use std::{
    ops::{Deref, DerefMut},
    path::Path,
    sync::{Mutex, MutexGuard},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// An open database that dereferences to its single connection.
pub(crate) struct Db(Database);

impl Deref for Db {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        self.0.connection()
    }
}

impl DerefMut for Db {
    fn deref_mut(&mut self) -> &mut Connection {
        self.0.connection_mut()
    }
}

static FIRST_USE: Mutex<()> = Mutex::new(());

/// Serialize in-process initialization of a store file that has no pages yet.
///
/// Turso 0.8.4 asserts when two connections of one in-process database race to
/// allocate page 1, so callers hold this guard until their schema transaction
/// commits. Files that already hold pages need no guard.
pub(crate) fn first_use_guard(path: &Path) -> Option<MutexGuard<'static, ()>> {
    let uninitialized = |path: &Path| match std::fs::symlink_metadata(path) {
        Ok(metadata) => metadata.is_file() && metadata.len() == 0,
        Err(error) => error.kind() == std::io::ErrorKind::NotFound,
    };
    if !uninitialized(path) {
        return None;
    }
    let guard = FIRST_USE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    uninitialized(path).then_some(guard)
}

/// Options shared by every writable multi-process store file.
pub(crate) fn store_options(busy_timeout: Duration) -> SqliteOptions {
    SqliteOptions {
        enable_wal: true,
        enable_foreign_keys: true,
        busy_timeout,
        wait_for_locks: true,
        require_jsonb: false,
        nofollow: true,
        max_supported_version: None,
        after_open: None,
        multiprocess_wal: true,
        enable_vacuum: false,
        enable_attach: false,
        ..SqliteOptions::default()
    }
}

/// Open a writable store file without following a final symlink.
pub(crate) fn open_writable(
    path: &Path,
    create: bool,
    busy_timeout: Duration,
) -> Result<Db, SqlitexError> {
    let mode = if create {
        OpenMode::ReadWriteCreate
    } else {
        OpenMode::ReadWriteExisting
    };
    Database::open(
        path,
        mode,
        &store_options(busy_timeout),
        CancellationToken::new(),
    )
    .map(Db)
}

/// Open a store file for non-mutating inspection.
pub(crate) fn open_read_only(path: &Path) -> Result<Db, SqlitexError> {
    let opts = SqliteOptions {
        require_jsonb: false,
        enable_foreign_keys: false,
        busy_timeout: Duration::from_secs(5),
        ..SqliteOptions::read_only_default()
    };
    Database::open(
        path,
        OpenMode::StrictReadOnly,
        &opts,
        CancellationToken::new(),
    )
    .map(Db)
}
