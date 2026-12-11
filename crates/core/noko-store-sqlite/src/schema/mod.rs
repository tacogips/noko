//! Schema admission and migration.
mod discard;
mod preflight;
pub mod riela;
mod staged;

use self::preflight::PinnedInspection;
use crate::policy::{
    CURRENT_GENERATION, ExclusiveRootAuthority, REGISTERED_SOURCES, SchemaProbe, decide_discard,
    has_complete_path,
};
use noko_flock::{LockFile, LockMode};
use noko_session::store::StoreError;
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use rusqlite::{Connection, OpenFlags};
use rustix::fs::{self, Mode, OFlags};
use std::{io::Read, path::Path};
use tokio_util::sync::CancellationToken;

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Read-only connection retaining any isolated recovery copy until close.
pub struct ReadOnlyDatabase {
    db: Database,
    _staged: Option<staged::StagedCopy>,
}

impl std::ops::Deref for ReadOnlyDatabase {
    type Target = Database;

    fn deref(&self) -> &Self::Target {
        &self.db
    }
}

/// Open an existing runtime database without acquiring the schema lock or creating files.
pub fn open_strict_read_only(root: &Path) -> Result<ReadOnlyDatabase, StoreError> {
    for attempt in 0..3 {
        match open_strict_read_only_once(root) {
            Err(StoreError::ConcurrentProbeMutation) if attempt < 2 => continue,
            result => return result,
        }
    }
    Err(StoreError::ConcurrentProbeMutation)
}

fn open_strict_read_only_once(root: &Path) -> Result<ReadOnlyDatabase, StoreError> {
    let pinned = PinnedInspection::open(root)?;
    let path = root.join("runtime-message-log.sqlite");
    if pinned.entries[0].is_none() {
        return if pinned.entries[1..].iter().any(Option::is_some) {
            Err(StoreError::OrphanSidecarsPresent { path })
        } else {
            Err(StoreError::NotFound)
        };
    }
    let needs_recovery = [1, 3].iter().any(|&i| {
        pinned.entries[i]
            .as_ref()
            .is_some_and(|entry| entry.size > 0)
    });
    let staged = if needs_recovery {
        let copy = staged::StagedCopy::create(&pinned)?;
        {
            let connection = Connection::open_with_flags(
                &copy.main,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(backend)?;
            let mode = connection
                .query_row("PRAGMA journal_mode = DELETE", [], |row| {
                    row.get::<_, String>(0)
                })
                .map_err(backend)?;
            if !mode.eq_ignore_ascii_case("delete") {
                return Err(StoreError::Backend(
                    "failed to recover staged database".into(),
                ));
            }
        }
        Some(copy)
    } else {
        None
    };
    let options = SqliteOptions {
        nofollow: true,
        wait_for_locks: false,
        require_jsonb: false,
        require_fts5: false,
        ..SqliteOptions::read_only_default()
    };
    let db = Database::open(
        staged
            .as_ref()
            .map_or(path.as_path(), |copy| copy.main.as_path()),
        OpenMode::ImmutableReadOnly,
        &options,
        CancellationToken::new(),
    )
    .map_err(backend)?;
    pinned.verify_unchanged()?;
    Ok(ReadOnlyDatabase {
        db,
        _staged: staged,
    })
}

/// Open a writable runtime database after non-mutating admission.
///
/// Nonempty WAL and rollback journals are inspected in an isolated staged copy.
pub fn open(root: &Path) -> Result<Database, StoreError> {
    open_with_authority(root, None)
}

/// Open using an externally attested exclusive directory mutation boundary.
pub fn open_with_authority(
    root: &Path,
    authority: Option<&ExclusiveRootAuthority>,
) -> Result<Database, StoreError> {
    let initial = PinnedInspection::open(root)?;
    let root_stat = fs::fstat(&initial.dir).map_err(backend)?;
    if root_stat.st_uid != rustix::process::geteuid().as_raw()
        || (root_stat.st_mode & 0o777) != 0o700
    {
        return Err(StoreError::Backend(
            "runtime root must be owned by the current user and private".into(),
        ));
    }
    match fs::mkdirat(&initial.dir, ".noko", Mode::from_raw_mode(0o700)) {
        Ok(()) | Err(rustix::io::Errno::EXIST) => (),
        Err(error) => return Err(backend(error)),
    }
    let lock_dir = fs::openat(
        &initial.dir,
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
    let mut pinned = PinnedInspection::open(root)?;
    let path = root.join("runtime-message-log.sqlite");
    if pinned.entries[0].is_none() && pinned.entries[1..].iter().any(Option::is_some) {
        let Some(authority) = authority else {
            return Err(StoreError::OrphanSidecarsPresent { path });
        };
        discard::orphan_sidecars(&pinned, root, authority)?;
        pinned = PinnedInspection::open(root)?;
    }
    let main = &pinned.entries[0];
    let sidecars = &pinned.entries[1..];
    let requires_copy = pinned.entries[1]
        .as_ref()
        .is_some_and(|entry| entry.size > 0)
        || pinned.entries[3]
            .as_ref()
            .is_some_and(|entry| entry.size > 0);
    let staged = if requires_copy {
        Some(staged::StagedCopy::create(&pinned)?)
    } else {
        None
    };
    let (mut generation, table_count, has_heads, has_legacy, is_riela) = if main
        .as_ref()
        .is_none_or(|entry| entry.size == 0)
    {
        (0, 0, false, false, false)
    } else {
        let connection = if let Some(copy) = &staged {
            Connection::open_with_flags(
                &copy.main,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(backend)?
        } else {
            let absolute = std::fs::canonicalize(&path).map_err(backend)?;
            let encoded = absolute
                .to_string_lossy()
                .bytes()
                .map(|b| {
                    if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
                        (b as char).to_string()
                    } else {
                        format!("%{b:02X}")
                    }
                })
                .collect::<String>();
            Connection::open_with_flags(
                format!("file:{encoded}?mode=ro&immutable=1"),
                OpenFlags::SQLITE_OPEN_READ_ONLY
                    | OpenFlags::SQLITE_OPEN_URI
                    | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(backend)?
        };
        let generation = connection
            .pragma_query_value(None, "user_version", |row| row.get::<_, u32>(0))
            .map_err(backend)?;
        let tables = connection.query_row("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND lower(substr(name, 1, 7)) <> 'sqlite_'", [], |row| row.get::<_, i64>(0)).map_err(backend)?;
        let legacy: bool = connection.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name IN ('workflow_runtime_snapshots','cli_workflow_sessions','workflow_messages'))", [], |row| row.get(0)).map_err(backend)?;
        let heads_table: bool = connection.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='definition_heads')", [], |row| row.get(0)).map_err(backend)?;
        let heads: bool = if heads_table {
            connection
                .query_row("SELECT EXISTS(SELECT 1 FROM definition_heads)", [], |row| {
                    row.get(0)
                })
                .map_err(backend)?
        } else {
            false
        };
        (
            generation,
            tables,
            heads,
            legacy,
            generation == 13 && riela::is_gen13(&connection)?,
        )
    };
    pinned.verify_unchanged()?;
    if generation > CURRENT_GENERATION {
        return Err(StoreError::FutureSchemaVersion {
            found: generation,
            max_supported: CURRENT_GENERATION,
        });
    }
    if generation == 0 && table_count == 0 && sidecars.iter().any(Option::is_some) {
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
            pinned = PinnedInspection::open(root)?;
            generation = 0;
        }
    }
    if (9..13).contains(&generation) && table_count > 0 {
        return Err(StoreError::Backend(format!(
            "migration for populated schema generation {generation} requires a verified historical layout"
        )));
    }
    let main = &pinned.entries[0];
    if let Some(entry) = main {
        let stat = fs::statat(
            &pinned.dir,
            "runtime-message-log.sqlite",
            rustix::fs::AtFlags::SYMLINK_NOFOLLOW,
        )
        .map_err(backend)?;
        if stat.st_uid != rustix::process::geteuid().as_raw()
            || stat.st_nlink != 1
            || stat.st_mode & 0o777 != 0o600
            || stat.st_ino as u64 != entry.inode
        {
            return Err(StoreError::Backend(
                "runtime database must be private and single-linked".into(),
            ));
        }
        let delete_mode = if entry.size >= 20 {
            let fd = fs::openat(
                &pinned.dir,
                "runtime-message-log.sqlite",
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(backend)?;
            let mut header = [0_u8; 20];
            std::fs::File::from(fd)
                .read_exact(&mut header)
                .map_err(backend)?;
            header[18..20] == [1, 1]
        } else {
            false
        };
        if delete_mode {
            let ro = Connection::open_with_flags(
                &path,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(backend)?;
            let checked: u32 = ro
                .pragma_query_value(None, "user_version", |row| row.get(0))
                .map_err(backend)?;
            if checked != generation {
                return Err(StoreError::ConcurrentProbeMutation);
            }
        }
    }
    pinned.verify_unchanged()?;
    if main.is_none() {
        let _new = fs::openat(
            &pinned.dir,
            "runtime-message-log.sqlite",
            OFlags::RDWR | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )
        .map_err(backend)?;
    }
    let options = SqliteOptions {
        enable_wal: false,
        enable_foreign_keys: true,
        max_supported_version: None,
        incremental_auto_vacuum_for_new_file: generation == 0,
        require_jsonb: false,
        require_fts5: false,
        nofollow: true,
        after_open: None,
        ..SqliteOptions::default()
    };
    let mut db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &options,
        CancellationToken::new(),
    )
    .map_err(backend)?;
    let connection = db.connection_mut();
    connection
        .execute_batch("BEGIN IMMEDIATE")
        .map_err(backend)?;
    let actual: u32 = connection
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(backend)?;
    connection.execute_batch("ROLLBACK").map_err(backend)?;
    if actual != generation {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let mode: String = connection
        .query_row("PRAGMA journal_mode = WAL", [], |row| row.get(0))
        .map_err(backend)?;
    if !mode.eq_ignore_ascii_case("wal") {
        return Err(StoreError::Backend("failed to enable WAL".into()));
    }
    if is_riela {
        let (busy, _, _): (i64, i64, i64) = connection
            .query_row("PRAGMA wal_checkpoint(FULL)", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .map_err(backend)?;
        if busy != 0 {
            return Err(StoreError::Backend("Riela WAL checkpoint is busy".into()));
        }
    }
    noko_sqlitex::verify_features(connection, true, false).map_err(backend)?;
    let tx = connection
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(backend)?;
    let actual: u32 = tx
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(backend)?;
    if actual != generation {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let imported = if is_riela {
        let snapshots = riela::snapshots(&tx)?;
        riela::archive(&tx)?;
        snapshots
    } else {
        Vec::new()
    };
    tx.execute_batch(crate::session::SCHEMA).map_err(backend)?;
    tx.execute_batch(crate::definition_apply::SCHEMA)
        .map_err(backend)?;
    tx.execute_batch(crate::git_lineage::SCHEMA)
        .map_err(backend)?;
    tx.execute_batch(crate::auxiliary::SCHEMA)
        .map_err(backend)?;
    tx.execute_batch(crate::journal::SCHEMA).map_err(backend)?;
    tx.execute_batch(crate::manager_control::SCHEMA)
        .map_err(backend)?;
    tx.execute_batch(crate::inbound_receipts::SCHEMA)
        .map_err(backend)?;
    crate::inbound_receipts::migrate(&tx)?;
    crate::loop_baseline::migrate(&tx)?;
    tx.execute_batch(crate::definition_history::SCHEMA)
        .map_err(backend)?;
    tx.execute_batch(crate::routine::SCHEMA).map_err(backend)?;
    tx.execute_batch(crate::backend_events::SCHEMA)
        .map_err(backend)?;
    for snapshot in &imported {
        crate::session::save(&crate::tx::Tx::new(&tx), snapshot)?;
    }
    tx.pragma_update(None, "user_version", CURRENT_GENERATION)
        .map_err(backend)?;
    tx.commit().map_err(backend)?;
    Ok(db)
}
