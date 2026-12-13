//! Raw Turso handles used to build and inspect store fixtures.
#![allow(dead_code)]
use noko_sqlitex::turso::{Connection, Database, OpenMode, SqliteOptions, SqlitexError};
use std::{ops::Deref, path::Path};
use tokio_util::sync::CancellationToken;

/// A fixture database that dereferences to its connection.
pub struct Raw(pub Database);

impl Deref for Raw {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        self.0.connection()
    }
}

impl std::ops::DerefMut for Raw {
    fn deref_mut(&mut self) -> &mut Connection {
        self.0.connection_mut()
    }
}

/// Options matching the multi-process stores.
pub fn options() -> SqliteOptions {
    SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    }
}

/// Open or create a multi-process WAL fixture database.
pub fn try_raw(path: &Path) -> Result<Raw, SqlitexError> {
    Database::open(
        path,
        OpenMode::ReadWriteCreate,
        &options(),
        CancellationToken::new(),
    )
    .map(Raw)
}

/// Open or create a multi-process WAL fixture database, panicking on failure.
pub fn raw(path: &Path) -> Raw {
    try_raw(path).unwrap()
}

/// Open a fixture for non-mutating reads.
pub fn read_only(path: &Path) -> Raw {
    let opts = SqliteOptions {
        require_jsonb: false,
        enable_foreign_keys: false,
        ..SqliteOptions::read_only_default()
    };
    Database::open(path, OpenMode::ReadOnly, &opts, CancellationToken::new())
        .map(Raw)
        .unwrap()
}

/// Options for exclusive single-process cache fixtures.
pub fn cache_options() -> SqliteOptions {
    SqliteOptions {
        require_jsonb: false,
        enable_foreign_keys: false,
        multiprocess_wal: false,
        ..SqliteOptions::default()
    }
}

/// Open a cache fixture exclusively; the caller must checkpoint before use.
pub fn cache_raw(path: &Path, create: bool) -> Raw {
    let mode = if create {
        OpenMode::ReadWriteCreate
    } else {
        OpenMode::ReadWriteExisting
    };
    Database::open(path, mode, &cache_options(), CancellationToken::new())
        .map(Raw)
        .unwrap()
}

/// Run `sql` against a cache file, then fold the WAL back into the main file and
/// leave the sidecar in the `0600` empty state admission expects.
pub fn cache_fixture(path: &Path, create: bool, sql: &str) {
    let db = cache_raw(path, create);
    db.execute_batch(sql).unwrap();
    let (busy, log, checkpointed): (i64, i64, i64) = db
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .unwrap();
    assert_eq!((busy, log), (0, checkpointed));
    db.0.close().unwrap();
    restrict_wal(path);
}

/// Give an existing cache WAL sidecar the owner-only mode admission requires.
pub fn restrict_wal(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut wal = path.as_os_str().to_owned();
        wal.push("-wal");
        if std::fs::symlink_metadata(&wal).is_ok() {
            std::fs::set_permissions(&wal, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
    }
}

/// Count rows of a cache fixture through a read-only snapshot.
pub fn cache_count(path: &Path, sql: &str) -> i64 {
    read_only(path).query_row(sql, (), |r| r.get(0)).unwrap()
}
