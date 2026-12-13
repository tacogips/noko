//! Gated writable admission: inode gate, header admission, schema preflight,
//! open, and identity record.
//!
//! See `gate.rs` for the invariant: the facade never opens and closes a
//! descriptor on an inode held open by a live in-process `turso` database.
use super::gate::{self, CoreDatabase, InodeGuard};
use super::snapshot::{Captured, capture_under};
use super::{Connection, NoFollowIo, OpenMode, SqliteOptions, SqlitexError};
use ::turso::core::io::FileId;
use std::os::fd::IntoRawFd;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[cfg(test)]
thread_local! {
    /// Test-only hook run after the schema preflight and before the writable open.
    pub(crate) static AFTER_PREFLIGHT_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

/// Opens a writable database while holding its inode gate across the header
/// admission, preflight, `open_file_with_flags`, and identity record.
pub(super) fn open_writable(
    path: &Path,
    mode: OpenMode,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
) -> Result<Arc<CoreDatabase>, SqlitexError> {
    let (guard, created) = admit(path, mode)?;
    if !created && let Some(admission) = &opts.header_admission {
        super::header::admit_header(&guard, path, admission)?;
    }
    if !created && let Some(max) = opts.max_supported_version {
        preflight(&guard, path, opts, cancel, max)?;
    }
    run_after_preflight_hook();
    let io = Arc::new(NoFollowIo::from_native_path(
        path.to_path_buf(),
        true,
        mode == OpenMode::ReadWriteExisting,
        Some(guard.id()),
    ));
    let logical = io.logical_main().to_owned();
    // Turso reuses these flags for the `-wal` sidecar, so `Create` is always
    // requested: a fully checkpointed database may have no sidecars on disk.
    // The main file is never created here: it already exists (it was gated
    // above) and `NoFollowIo` refuses `O_CREAT` on the main path whenever
    // `main_must_exist` or an expected identity is set.
    let flags = ::turso::core::OpenFlags::Create;
    let dbopts = ::turso::core::DatabaseOpts::new()
        .with_multiprocess_wal(opts.multiprocess_wal)
        .with_vacuum(opts.enable_vacuum)
        .with_attach(opts.enable_attach);
    let db = ::turso::core::Database::open_file_with_flags(
        io.clone(),
        &logical,
        flags,
        dbopts,
        None,
        Arc::new(::turso::core::SqliteDialect),
    )
    .map_err(|e| io.take_open_failure().unwrap_or_else(|| e.into()))?;
    verify_and_record_opened_identity(path, opts.nofollow, &db, &io, guard.id())?;
    drop(guard);
    Ok(db)
}

/// Resolves the inode to gate. An absent path (create mode) is created empty
/// with `O_CREAT | O_EXCL` first, so the gate is taken on the new inode before
/// Turso opens, locks, or registers it.
fn admit(path: &Path, mode: OpenMode) -> Result<(InodeGuard, bool), SqlitexError> {
    for _ in 0..3 {
        if let Some(id) = gate::path_identity(path)? {
            return Ok((gate::lock_inode(id), false));
        }
        if mode == OpenMode::ReadWriteExisting {
            return Err(SqlitexError::CantOpen("database does not exist".into()));
        }
        match std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(path)
        {
            Ok(file) => {
                let meta = file.metadata()?;
                let guard = gate::lock_inode(FileId {
                    dev: meta.dev(),
                    ino: meta.ino(),
                });
                if gate::live_database(guard.id()).is_some() {
                    // A concurrent writable open won the race to the new inode; closing
                    // this descriptor would release its lock, so leak it instead.
                    let _leaked = file.into_raw_fd();
                } else {
                    drop(file);
                }
                return Ok((guard, true));
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error.into()),
        }
    }
    Err(SqlitexError::Busy)
}

/// Verifies `user_version <= max` for the gated inode without ever opening a
/// descriptor on it while a live in-process database holds it.
fn preflight(
    guard: &InodeGuard,
    path: &Path,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
    max: u32,
) -> Result<(), SqlitexError> {
    let found: u32 = match capture_under(guard, path, opts, cancel)? {
        Captured::Live(live) => Connection::new(live.connect()?, cancel.clone())
            .pragma_query_value(None, "user_version", |r| r.get(0))?,
        Captured::Snapshot(snapshot) => {
            if snapshot.source_id() != guard.id() {
                return Err(SqlitexError::FileReplaced(path.to_path_buf()));
            }
            let (_db, conn) = snapshot.open_readonly()?;
            Connection::new(conn, cancel.clone())
                .pragma_query_value(None, "user_version", |r| r.get(0))?
        }
    };
    if found > max {
        return Err(SqlitexError::FutureSchemaVersion {
            found,
            max_supported: max,
        });
    }
    Ok(())
}

fn run_after_preflight_hook() {
    #[cfg(test)]
    {
        let hook = AFTER_PREFLIGHT_HOOK.with(|hook| hook.borrow_mut().take());
        if let Some(hook) = hook {
            hook();
        }
    }
}

/// Binds the database Turso returned to the gated inode before any connection
/// or mutation, failing closed on replacement or symlink swaps.
///
/// A registry miss is verified by `NoFollowIo` (`fstat` before `lock_file`).
/// A registry hit performs zero I/O inside Turso, so it is verified with a
/// path-only `lstat(2)`: opening and closing a second descriptor here would
/// release the live database's process-scoped `fcntl` lock.
fn verify_and_record_opened_identity(
    path: &Path,
    nofollow: bool,
    db: &Arc<CoreDatabase>,
    io: &NoFollowIo,
    gated: FileId,
) -> Result<(), SqlitexError> {
    let replaced = || SqlitexError::FileReplaced(path.to_path_buf());
    if let Some(actual) = io.opened_main_id() {
        if actual != gated {
            return Err(replaced());
        }
        return gate::record_identity(db, actual).map_err(|_| replaced());
    }
    let meta = if nofollow {
        std::fs::symlink_metadata(path)
    } else {
        std::fs::metadata(path)
    }
    .map_err(|_| replaced())?;
    if nofollow && meta.file_type().is_symlink() {
        return Err(SqlitexError::SymlinkRejected(path.to_path_buf()));
    }
    if !meta.is_file() {
        return Err(replaced());
    }
    let live = FileId {
        dev: meta.dev(),
        ino: meta.ino(),
    };
    match gate::tracked_identity(db) {
        Some(cached) if cached == live && cached == gated => Ok(()),
        _ => Err(replaced()),
    }
}

#[cfg(test)]
mod tests {
    use super::AFTER_PREFLIGHT_HOOK;
    use crate::turso::{Database, OpenMode, SqliteOptions, SqlitexError};
    use tokio_util::sync::CancellationToken;

    fn opts(multiprocess_wal: bool, max: Option<u32>) -> SqliteOptions {
        SqliteOptions {
            enable_wal: true,
            multiprocess_wal,
            require_jsonb: false,
            max_supported_version: max,
            ..SqliteOptions::default()
        }
    }

    fn open(path: &std::path::Path, opts: &SqliteOptions) -> Result<Database, SqlitexError> {
        Database::open(
            path,
            OpenMode::ReadWriteCreate,
            opts,
            CancellationToken::new(),
        )
    }

    #[test]
    fn cached_replacement_cannot_bypass_preflight_identity() {
        for multiprocess_wal in [true, false] {
            let dir = tempfile::tempdir().unwrap();
            let original = dir.path().join("original.db");
            let replacement = dir.path().join("replacement.db");
            let opts = opts(multiprocess_wal, Some(1));
            drop(open(&original, &opts).unwrap());
            let cached = open(&replacement, &opts).unwrap();
            cached
                .connection()
                .execute_batch("CREATE TABLE kept(v INTEGER); INSERT INTO kept VALUES (7)")
                .unwrap();
            let before = std::fs::read(&replacement).unwrap();
            let (from, to) = (replacement.clone(), original.clone());
            AFTER_PREFLIGHT_HOOK.with(|hook| {
                *hook.borrow_mut() = Some(Box::new(move || std::fs::rename(from, to).unwrap()));
            });
            let result = open(&original, &opts);
            assert!(
                matches!(&result, Err(SqlitexError::FileReplaced(path)) if *path == original),
                "multiprocess_wal={multiprocess_wal}: {:?}",
                result.err()
            );
            assert_eq!(std::fs::read(&original).unwrap(), before);
            let value: i64 = cached
                .connection()
                .query_row("SELECT v FROM kept", (), |row| row.get(0))
                .unwrap();
            assert_eq!(value, 7);
        }
    }

    #[test]
    fn cached_symlink_swap_cannot_bypass_nofollow_open() {
        for max in [Some(1), None] {
            let dir = tempfile::tempdir().unwrap();
            let victim = dir.path().join("victim.db");
            let target = dir.path().join("target.db");
            let opts = opts(false, max);
            let cached = open(&victim, &opts).unwrap();
            cached
                .connection()
                .execute_batch("CREATE TABLE kept(v INTEGER); INSERT INTO kept VALUES (9)")
                .unwrap();
            drop(open(&target, &opts).unwrap());
            let before = std::fs::read(&victim).unwrap();
            let (link, to) = (target.clone(), victim.clone());
            AFTER_PREFLIGHT_HOOK.with(|hook| {
                *hook.borrow_mut() = Some(Box::new(move || {
                    std::fs::remove_file(&link).unwrap();
                    std::os::unix::fs::symlink(to, &link).unwrap();
                }));
            });
            let result = open(&target, &opts);
            assert!(
                matches!(&result, Err(SqlitexError::SymlinkRejected(path)) if *path == target),
                "max={max:?}: {:?}",
                result.err()
            );
            assert_eq!(std::fs::read(&victim).unwrap(), before);
            let value: i64 = cached
                .connection()
                .query_row("SELECT v FROM kept", (), |row| row.get(0))
                .unwrap();
            assert_eq!(value, 9);
        }
    }
}
