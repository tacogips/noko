//! Single-copy pure-RAM capture of a pinned database for read-only inspection.
//!
//! The pinned main database (plus a present, non-empty `-wal`) is streamed once
//! into zeroizing memory and verified against its [`PinnedInspection`]
//! fingerprint. No named staging file is ever created (`D41-SNAPSHOT-PAYLOAD-LIFETIME`).
#![forbid(unsafe_code)]
use super::preflight::{EntryFingerprint, JOURNAL_INDEX, PinnedInspection};
use crate::error::backend;
use noko_session::store::StoreError;
use noko_sqlitex::turso::{Database, SqliteOptions};
use ring::digest::{Context, SHA256};
use rustix::fs::{self, Mode, OFlags};
use std::io::Read;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

const CHUNK: usize = 64 * 1024;

/// Options for an isolated in-memory read-only snapshot.
pub(crate) fn snapshot_options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        enable_foreign_keys: false,
        require_jsonb: false,
        wait_for_locks: false,
        nofollow: true,
        ..SqliteOptions::read_only_default()
    }
}

/// Fail closed on a hot rollback journal: Turso cannot replay SQLite rollback
/// journals and pre-migration files are outside the greenfield contract.
pub(crate) fn reject_hot_journal(pinned: &PinnedInspection) -> Result<(), StoreError> {
    if pinned.entries[0].is_some()
        && pinned.entries[JOURNAL_INDEX]
            .as_ref()
            .is_some_and(|entry| entry.size > 0)
    {
        return Err(StoreError::Backend(
            "rollback journal present: pre-migration SQLite database is not supported".into(),
        ));
    }
    Ok(())
}

/// Capture the pinned main database and WAL into RAM and open them read-only.
pub(crate) fn open_snapshot(pinned: &PinnedInspection) -> Result<Database, StoreError> {
    reject_hot_journal(pinned)?;
    let main = pinned.entries[0]
        .as_ref()
        .ok_or(StoreError::ConcurrentProbeMutation)?;
    let mut main_bytes = read_pinned(pinned, 0, main)?;
    let mut wal_bytes = match pinned.entries[1].as_ref() {
        Some(wal) if wal.size > 0 => Some(read_pinned(pinned, 1, wal)?),
        _ => None,
    };
    pinned.verify_unchanged()?;
    // Hand the single verified buffer over without copying; the emptied
    // zeroizing wrappers have nothing left to wipe.
    let main_vec = std::mem::take(&mut *main_bytes);
    let wal_vec = wal_bytes.as_mut().map(|bytes| std::mem::take(&mut **bytes));
    Database::open_memory_readonly_snapshot(
        main_vec,
        wal_vec,
        &snapshot_options(),
        CancellationToken::new(),
    )
    .map_err(backend)
}

fn read_pinned(
    pinned: &PinnedInspection,
    index: usize,
    expected: &EntryFingerprint,
) -> Result<Zeroizing<Vec<u8>>, StoreError> {
    let fd = fs::openat(
        &pinned.dir,
        pinned.names[index].as_str(),
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(backend)?;
    let stat = fs::fstat(&fd).map_err(backend)?;
    if stat.st_dev as u64 != expected.device
        || stat.st_ino as u64 != expected.inode
        || stat.st_size as u64 != expected.size
    {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let size = usize::try_from(expected.size)
        .map_err(|_| StoreError::Backend("database too large to inspect in memory".into()))?;
    let mut bytes = Zeroizing::new(Vec::new());
    bytes.try_reserve_exact(size).map_err(|error| {
        StoreError::Backend(format!("cannot allocate inspection buffer: {error}"))
    })?;
    let mut input = std::fs::File::from(fd);
    let mut digest = Context::new(&SHA256);
    let mut chunk = Zeroizing::new(vec![0_u8; CHUNK]);
    loop {
        let n = input.read(&mut chunk[..]).map_err(backend)?;
        if n == 0 {
            break;
        }
        if bytes.len() + n > size {
            return Err(StoreError::ConcurrentProbeMutation);
        }
        bytes.extend_from_slice(&chunk[..n]);
        digest.update(&chunk[..n]);
    }
    if bytes.len() != size || digest.finish().as_ref() != expected.digest.as_slice() {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    Ok(bytes)
}
