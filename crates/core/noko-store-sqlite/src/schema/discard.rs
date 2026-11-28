//! Attestation-gated destructive cleanup over verified directory entries.
use super::preflight::PinnedInspection;
use crate::policy::ExclusiveRootAuthority;
use noko_flock::{LockFile, LockMode};
use noko_session::store::StoreError;
use rustix::fs::{self, AtFlags, Mode, OFlags};
use std::path::Path;

const ENTRIES: [&str; 4] = [
    "runtime-message-log.sqlite",
    "runtime-message-log.sqlite-wal",
    "runtime-message-log.sqlite-shm",
    "runtime-message-log.sqlite-journal",
];
fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

fn verify_entries(pinned: &PinnedInspection) -> Result<(), StoreError> {
    pinned.verify_unchanged()?;
    for (index, name) in ENTRIES.iter().enumerate() {
        if let Some(expected) = &pinned.entries[index] {
            let stat =
                fs::statat(&pinned.dir, *name, AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
            if stat.st_dev as u64 != expected.device
                || stat.st_ino as u64 != expected.inode
                || stat.st_uid != rustix::process::geteuid().as_raw()
                || stat.st_nlink != 1
            {
                return Err(StoreError::ConcurrentProbeMutation);
            }
        }
    }
    Ok(())
}
fn remove(
    pinned: &PinnedInspection,
    root: &Path,
    index: usize,
    partial: bool,
) -> Result<(), StoreError> {
    fs::unlinkat(&pinned.dir, ENTRIES[index], AtFlags::empty()).map_err(|error| {
        StoreError::DiscardRemovalFailed {
            path: root.join(ENTRIES[index]),
            partial,
            source: error.into(),
        }
    })
}

/// Remove verified legacy main database first, then its sidecars.
pub(crate) fn present_main(
    pinned: &PinnedInspection,
    root: &Path,
    _authority: &ExclusiveRootAuthority,
) -> Result<(), StoreError> {
    if pinned.entries[0].is_none() {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let fd = fs::openat(
        &pinned.dir,
        ENTRIES[0],
        OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(backend)?;
    let stat = fs::fstat(&fd).map_err(backend)?;
    let expected = pinned.entries[0]
        .as_ref()
        .ok_or(StoreError::ConcurrentProbeMutation)?;
    if stat.st_dev as u64 != expected.device || stat.st_ino as u64 != expected.inode {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let lock = LockFile::from_file(std::fs::File::from(fd));
    if !lock.try_lock(LockMode::Exclusive).map_err(backend)? {
        return Err(StoreError::Backend(
            "runtime database lock unavailable".into(),
        ));
    }
    verify_entries(pinned)?;
    remove(pinned, root, 0, false)?;
    for index in 1..ENTRIES.len() {
        if pinned.entries[index].is_some() {
            remove(pinned, root, index, true)?;
        }
    }
    pinned.verify_absent()?;
    Ok(())
}

/// Remove sidecars only when the main database is absent; no main-file lock exists.
pub(crate) fn orphan_sidecars(
    pinned: &PinnedInspection,
    root: &Path,
    _authority: &ExclusiveRootAuthority,
) -> Result<(), StoreError> {
    if pinned.entries[0].is_some() {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    verify_entries(pinned)?;
    for index in 1..ENTRIES.len() {
        if pinned.entries[index].is_some() {
            remove(pinned, root, index, true)?;
        }
    }
    pinned.verify_absent()?;
    Ok(())
}
