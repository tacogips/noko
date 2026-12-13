//! Shared Turso database handles for the memory and key-value stores.
use noko_sqlitex::turso::{
    Connection, Database, HeaderAdmission, OpenMode, SqliteOptions, SqlitexError, StoreHeader,
};
use std::{
    ops::{Deref, DerefMut},
    path::Path,
    sync::{Arc, Mutex, MutexGuard},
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

/// Schema versions a store opener can create or migrate.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct SupportedVersions {
    /// Lowest accepted `user_version`.
    pub(crate) min: i32,
    /// Highest accepted `user_version`.
    pub(crate) max: i32,
    /// Also accept `user_version = 0` when the database holds no schema objects.
    pub(crate) empty_zero: bool,
}

impl SupportedVersions {
    fn accepts(self, version: i32, schema_empty: bool) -> bool {
        (self.min..=self.max).contains(&version)
            || (self.empty_zero && version == 0 && schema_empty)
    }

    /// The typed refusal for an out-of-range version; [`OpenError::from`]
    /// maps it back to [`OpenError::UnsupportedVersion`].
    fn refusal(self, version: i32) -> SqlitexError {
        // `found` carries the raw 32-bit `user_version` bits (negative versions
        // wrap), decoded again by `OpenError::from`.
        let found = version.cast_unsigned();
        if version > self.max {
            SqlitexError::FutureSchemaVersion {
                found,
                max_supported: self.max.cast_unsigned(),
            }
        } else {
            SqlitexError::UnmigratableSchemaVersion {
                found,
                min_supported: self.min.cast_unsigned(),
            }
        }
    }
}

/// Failure to admit a store file for writing.
#[derive(Debug)]
pub(crate) enum OpenError {
    /// The file's `user_version` (or schema state) is outside the opener's range.
    UnsupportedVersion(i64),
    /// Facade failure, or an out-of-contract file format refused as
    /// [`SqlitexError::CantOpen`] before Turso opened the file.
    Sqlite(SqlitexError),
}

impl From<SqlitexError> for OpenError {
    fn from(error: SqlitexError) -> Self {
        match error {
            // Store options set no `max_supported_version`, so these only come
            // from the header admission below.
            SqlitexError::FutureSchemaVersion { found, .. }
            | SqlitexError::UnmigratableSchemaVersion { found, .. } => {
                Self::UnsupportedVersion(i64::from(found.cast_signed()))
            }
            other => Self::Sqlite(other),
        }
    }
}

/// Header admission for an existing, non-empty store file.
///
/// The facade runs it inside its per-inode open gate before Turso opens the
/// file (see `noko_sqlitex::turso::StoreHeader`), from one 108-byte header read
/// (skipped entirely when the inode is already live in this process), so a
/// refused file stays byte-identical with no new sidecars:
/// - an invalid magic or page size, a non-WAL header (bytes 18/19 not both
///   `2`), or a non-empty or non-regular `-journal` is refused as
///   `CantOpen("refused out-of-contract store file: ...")`;
/// - when no `-wal` frames can supersede the main-file header, a
///   `user_version`/empty-schema state outside `supported` is refused with a
///   typed version error. Otherwise the file is already WAL-format, and the
///   opener's `PRAGMA user_version` check after the writable open decides; that
///   open may create a `-tshm` beside the existing `-wal`.
fn header_admission(supported: SupportedVersions) -> HeaderAdmission {
    Arc::new(move |header: &StoreHeader| {
        header.check_wal_format()?;
        if header.main_file_is_authoritative()
            && !supported.accepts(header.user_version, header.schema_empty)
        {
            return Err(supported.refusal(header.user_version));
        }
        Ok(())
    })
}

/// Open a writable store file without following a final symlink.
///
/// An existing non-empty file is admitted through [`header_admission`] first.
pub(crate) fn open_writable(
    path: &Path,
    create: bool,
    busy_timeout: Duration,
    supported: SupportedVersions,
) -> Result<Db, OpenError> {
    let mode = if create {
        OpenMode::ReadWriteCreate
    } else {
        OpenMode::ReadWriteExisting
    };
    let opts = SqliteOptions {
        header_admission: Some(header_admission(supported)),
        ..store_options(busy_timeout)
    };
    Database::open(path, mode, &opts, CancellationToken::new())
        .map(Db)
        .map_err(OpenError::from)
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
