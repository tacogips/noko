//! Schema admission and migration.
#![forbid(unsafe_code)]
mod discard;
pub(crate) mod live;
mod migrate;
mod preflight;
pub mod riela;
mod staged;

use self::preflight::PinnedInspection;
use crate::error::backend;
use crate::policy::{
    CURRENT_GENERATION, ExclusiveRootAuthority, REGISTERED_SOURCES, SchemaProbe, decide_discard,
    has_complete_path,
};
use noko_flock::{LockFile, LockMode};
use noko_session::store::StoreError;
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
use rustix::fs::{self, AtFlags, Mode, OFlags};
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// Read-only database: an isolated in-memory snapshot, or a `query_only` view
/// of a database this process already holds open.
pub struct ReadOnlyDatabase {
    db: Database,
    main_dev_ino: Option<(u64, u64)>,
}

impl ReadOnlyDatabase {
    /// Device and inode of the original live database.
    #[must_use]
    pub fn main_dev_ino(&self) -> Option<(u64, u64)> {
        self.main_dev_ino
    }

    /// Begin a deferred read transaction; it rolls back when dropped.
    pub fn transaction(
        &mut self,
    ) -> Result<noko_sqlitex::turso::Txn<'_>, noko_sqlitex::turso::SqlitexError> {
        self.db.connection_mut().transaction()
    }
}

fn split_db_path(path: &Path) -> Result<(&Path, &str), StoreError> {
    if !path.is_absolute() {
        return Err(StoreError::Backend("database path must be absolute".into()));
    }
    let parent = path
        .parent()
        .ok_or_else(|| backend("database parent is missing"))?;
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| backend("invalid database filename"))?;
    Ok((parent, name))
}

impl std::ops::Deref for ReadOnlyDatabase {
    type Target = Database;

    fn deref(&self) -> &Self::Target {
        &self.db
    }
}

/// Writable options for an admitted multi-process session store.
pub(crate) fn writable_options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: true,
        multiprocess_wal: true,
        enable_foreign_keys: true,
        max_supported_version: None,
        require_jsonb: true,
        nofollow: true,
        after_open: None,
        ..SqliteOptions::default()
    }
}

/// Open a session-store file writable without schema admission.
///
/// For maintenance callers (retention, pruning) that operate on an existing
/// store. The handle is registered as live, so store admission in this process
/// never opens a descriptor on its inode while it is held.
pub fn open_live_writable(path: &Path) -> Result<Database, noko_sqlitex::turso::SqlitexError> {
    let _admission = live::admission();
    let db = Database::open(
        path,
        OpenMode::ReadWriteCreate,
        &writable_options(),
        CancellationToken::new(),
    )?;
    let meta = std::fs::symlink_metadata(path)?;
    live::register(
        (
            std::os::unix::fs::MetadataExt::dev(&meta),
            std::os::unix::fs::MetadataExt::ino(&meta),
        ),
        &db,
    );
    Ok(db)
}

/// Open an existing runtime database without acquiring the schema lock or creating files.
pub fn open_strict_read_only(root: &Path) -> Result<ReadOnlyDatabase, StoreError> {
    open_db_file_strict_read_only(&root.join("runtime-message-log.sqlite"))
}

/// Open a configured database without creating or modifying the live files.
pub fn open_db_file_strict_read_only(path: &Path) -> Result<ReadOnlyDatabase, StoreError> {
    let (root, name) = split_db_path(path)?;
    for attempt in 0..3 {
        match open_strict_read_only_once(root, name) {
            Err(StoreError::ConcurrentProbeMutation) if attempt < 2 => continue,
            result => return result,
        }
    }
    Err(StoreError::ConcurrentProbeMutation)
}

/// Open an admitted generation-15 database for recovery without creating or migrating it.
pub fn open_existing_gen15_db_file(
    path: &Path,
    expected_dev_ino: (u64, u64),
) -> Result<Database, StoreError> {
    let (root, name) = split_db_path(path)?;
    let inspected = open_db_file_strict_read_only(path)?;
    if inspected.main_dev_ino() != Some(expected_dev_ino)
        || inspected.user_version().map_err(backend)? != CURRENT_GENERATION
    {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    drop(inspected);
    let _admission = live::admission();
    let pinned = PinnedInspection::open_identity(root, name)?;
    let root_stat = fs::fstat(&pinned.dir).map_err(backend)?;
    let stat = fs::statat(&pinned.dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
    if pinned.main_dev_ino() != Some(expected_dev_ino)
        || (stat.st_dev as u64, stat.st_ino as u64) != expected_dev_ino
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_nlink != 1
        || stat.st_mode & 0o777 != 0o600
        || root_stat.st_uid != rustix::process::geteuid().as_raw()
        || root_stat.st_mode & 0o777 != 0o700
    {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let db = Database::open(
        path,
        OpenMode::ReadWriteExisting,
        &writable_options(),
        CancellationToken::new(),
    )
    .map_err(backend)?;
    let after = fs::statat(&pinned.dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
    if (after.st_dev as u64, after.st_ino as u64) != expected_dev_ino
        || db.user_version().map_err(backend)? != CURRENT_GENERATION
    {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    live::register(expected_dev_ino, &db);
    Ok(db)
}

fn open_strict_read_only_once(root: &Path, name: &str) -> Result<ReadOnlyDatabase, StoreError> {
    let _admission = live::admission();
    let identity = PinnedInspection::open_identity(root, name)?;
    let path = root.join(name);
    let Some(main_dev_ino) = identity.main_dev_ino() else {
        return if identity.entries[1..].iter().any(Option::is_some) {
            Err(StoreError::OrphanSidecarsPresent { path })
        } else {
            Err(StoreError::NotFound)
        };
    };
    if live::is_live(main_dev_ino) {
        // Never open a descriptor on an inode this process holds open: serve the
        // read through the live database (`query_only`) instead.
        let db = Database::open(
            &path,
            OpenMode::StrictReadOnly,
            &staged::snapshot_options(),
            CancellationToken::new(),
        )
        .map_err(backend)?;
        identity.verify_unchanged()?;
        return Ok(ReadOnlyDatabase {
            db,
            main_dev_ino: Some(main_dev_ino),
        });
    }
    let pinned = PinnedInspection::open_file(root, name)?;
    if pinned.main_dev_ino() != Some(main_dev_ino) {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let db = staged::open_snapshot(&pinned)?;
    Ok(ReadOnlyDatabase {
        db,
        main_dev_ino: Some(main_dev_ino),
    })
}

/// Open a writable runtime database after non-mutating admission.
///
/// Nonempty WAL files are inspected through an isolated in-memory snapshot.
pub fn open(root: &Path) -> Result<Database, StoreError> {
    open_with_authority(root, None)
}

/// Open using an externally attested exclusive directory mutation boundary.
pub fn open_with_authority(
    root: &Path,
    authority: Option<&ExclusiveRootAuthority>,
) -> Result<Database, StoreError> {
    open_file_with_authority(root, "runtime-message-log.sqlite", authority)
}

/// Open a configured database with the same admission rules as the legacy opener.
pub fn open_db_file(path: &Path) -> Result<Database, StoreError> {
    let (root, name) = split_db_path(path)?;
    open_file_with_authority(root, name, None)
}

/// Facts read from a non-live database during admission.
struct Probe {
    generation: u32,
    table_count: i64,
    has_heads: bool,
    has_legacy: bool,
    is_riela: bool,
}

fn probe_snapshot(pinned: &PinnedInspection) -> Result<Probe, StoreError> {
    if pinned.entries[0]
        .as_ref()
        .is_none_or(|entry| entry.size == 0)
    {
        staged::reject_hot_journal(pinned)?;
        return Ok(Probe {
            generation: 0,
            table_count: 0,
            has_heads: false,
            has_legacy: false,
            is_riela: false,
        });
    }
    let snapshot = staged::open_snapshot(pinned)?;
    let connection = snapshot.connection();
    let generation = connection
        .pragma_query_value(None, "user_version", |row| row.get::<_, u32>(0))
        .map_err(backend)?;
    let table_count = connection.query_row("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND lower(substr(name, 1, 7)) <> 'sqlite_'", (), |row| row.get::<_, i64>(0)).map_err(backend)?;
    let legacy = connection.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name IN ('workflow_runtime_snapshots','cli_workflow_sessions','workflow_messages'))", (), |row| row.get::<_, i64>(0)).map_err(backend)? != 0;
    let heads_table = connection.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='definition_heads')", (), |row| row.get::<_, i64>(0)).map_err(backend)? != 0;
    let has_heads = heads_table
        && connection
            .query_row("SELECT EXISTS(SELECT 1 FROM definition_heads)", (), |row| {
                row.get::<_, i64>(0)
            })
            .map_err(backend)?
            != 0;
    Ok(Probe {
        generation,
        table_count,
        has_heads,
        has_legacy: legacy,
        is_riela: generation == 13 && riela::is_gen13(connection)?,
    })
}

fn open_lock_dir(dir: &impl std::os::fd::AsFd) -> Result<LockFile, StoreError> {
    let root_stat = fs::fstat(dir).map_err(backend)?;
    if root_stat.st_uid != rustix::process::geteuid().as_raw()
        || (root_stat.st_mode & 0o777) != 0o700
    {
        return Err(StoreError::Backend(
            "runtime root must be owned by the current user and private".into(),
        ));
    }
    match fs::mkdirat(dir, ".noko", Mode::from_raw_mode(0o700)) {
        Ok(()) | Err(rustix::io::Errno::EXIST) => (),
        Err(error) => return Err(backend(error)),
    }
    let lock_dir = fs::openat(
        dir,
        ".noko",
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(backend)?;
    let lock_stat = fs::fstat(&lock_dir).map_err(backend)?;
    if lock_stat.st_uid != rustix::process::geteuid().as_raw() || lock_stat.st_mode & 0o777 != 0o700
    {
        return Err(StoreError::Backend(
            "runtime lock directory must be private".into(),
        ));
    }
    let lock = LockFile::open_at(std::os::fd::AsFd::as_fd(&lock_dir), "runtime-schema.lock")
        .map_err(backend)?;
    lock.lock(LockMode::Exclusive).map_err(backend)?;
    Ok(lock)
}

fn check_private_main(pinned: &PinnedInspection, name: &str) -> Result<(), StoreError> {
    if let Some(entry) = &pinned.entries[0] {
        let stat = fs::statat(&pinned.dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
        if stat.st_uid != rustix::process::geteuid().as_raw()
            || stat.st_nlink != 1
            || stat.st_mode & 0o777 != 0o600
            || stat.st_ino as u64 != entry.inode
        {
            return Err(StoreError::Backend(
                "runtime database must be private and single-linked".into(),
            ));
        }
    }
    Ok(())
}

fn open_file_with_authority(
    root: &Path,
    name: &str,
    authority: Option<&ExclusiveRootAuthority>,
) -> Result<Database, StoreError> {
    let initial = PinnedInspection::open_identity(root, name)?;
    let _lock = open_lock_dir(&initial.dir)?;
    let _admission = live::admission();
    let path = root.join(name);
    let identity = PinnedInspection::open_identity(root, name)?;
    if let Some(id) = identity.main_dev_ino().filter(|id| live::is_live(*id)) {
        // Already admitted and open in this process: share the live database
        // without opening a descriptor on its inode.
        check_private_main(&identity, name)?;
        let db = Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &writable_options(),
            CancellationToken::new(),
        )
        .map_err(backend)?;
        identity.verify_unchanged()?;
        if db.user_version().map_err(backend)? != CURRENT_GENERATION {
            return Err(StoreError::ConcurrentProbeMutation);
        }
        live::register(id, &db);
        return Ok(db);
    }
    let mut pinned = PinnedInspection::open_file(root, name)?;
    if pinned.entries[0].is_none() && pinned.entries[1..].iter().any(Option::is_some) {
        let Some(authority) = authority else {
            return Err(StoreError::OrphanSidecarsPresent { path });
        };
        discard::orphan_sidecars(&pinned, root, authority)?;
        pinned = PinnedInspection::open_file(root, name)?;
    }
    let Probe {
        mut generation,
        table_count,
        has_heads,
        has_legacy,
        is_riela,
    } = probe_snapshot(&pinned)?;
    pinned.verify_unchanged()?;
    if generation > CURRENT_GENERATION {
        return Err(StoreError::FutureSchemaVersion {
            found: generation,
            max_supported: CURRENT_GENERATION,
        });
    }
    if generation == 0 && table_count == 0 && pinned.entries[1..].iter().any(Option::is_some) {
        return Err(StoreError::OrphanSidecarsPresent { path });
    }
    if (generation == 0 && table_count != 0)
        || (generation != 0
            && !has_complete_path(generation, CURRENT_GENERATION, REGISTERED_SOURCES))
    {
        let probe = SchemaProbe {
            writable: true,
            stamped: generation,
            has_definition_heads: has_heads,
            has_qualifying_legacy_table: has_legacy,
        };
        if !decide_discard(&probe) || authority.is_none() {
            return Err(StoreError::IncompatibleSchemaRequiresManualDiscard {
                path,
                stamped_generation: generation,
            });
        }
        if let Some(authority) = authority {
            discard::present_main(&pinned, root, authority)?;
            pinned = PinnedInspection::open_file(root, name)?;
            generation = 0;
        }
    }
    if (9..13).contains(&generation) && table_count > 0 {
        return Err(StoreError::Backend(format!(
            "migration for populated schema generation {generation} requires a verified historical layout"
        )));
    }
    check_private_main(&pinned, name)?;
    pinned.verify_unchanged()?;
    if pinned.entries[0].is_none() {
        let _new = fs::openat(
            &pinned.dir,
            name,
            OFlags::RDWR | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )
        .map_err(backend)?;
    }
    let created = PinnedInspection::open_identity(root, name)?;
    let id = created
        .main_dev_ino()
        .ok_or(StoreError::ConcurrentProbeMutation)?;
    if pinned
        .main_dev_ino()
        .is_some_and(|pinned_id| pinned_id != id)
    {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let mut db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &writable_options(),
        CancellationToken::new(),
    )
    .map_err(backend)?;
    migrate::run(&mut db, generation, is_riela)?;
    live::register(id, &db);
    Ok(db)
}

#[cfg(test)]
mod live_tests;
