//! Reuse one parsed canonical store while its filesystem metadata is unchanged.
//!
//! The cache never relaxes admission: every lookup re-applies the directory and
//! file policies, and any anomaly is a miss so that the uncached read path
//! reports the error. Errors, absence and legacy fallbacks are never stored.

use std::{
    path::Path,
    sync::{Arc, RwLock},
};

use super::State;

/// Metadata identifying one published version of the canonical store file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Fingerprint {
    dev: u64,
    ino: u64,
    modified: (i64, i64),
    changed: (i64, i64),
    size: u64,
}

struct Entry {
    fingerprint: Fingerprint,
    state: Arc<State>,
}

/// The most recently validated canonical state of one store.
#[derive(Default)]
pub(super) struct StateCache {
    entry: Arc<RwLock<Option<Entry>>>,
}

impl StateCache {
    /// Return the cached state only for exactly this file version.
    /// A poisoned lock is always a miss.
    pub(super) fn get(&self, fingerprint: Fingerprint) -> Option<Arc<State>> {
        let entry = self.entry.read().ok()?;
        entry
            .as_ref()
            .filter(|entry| entry.fingerprint == fingerprint)
            .map(|entry| Arc::clone(&entry.state))
    }

    /// Remember a validated state. A poisoned lock leaves the cache unused.
    pub(super) fn put(&self, fingerprint: Fingerprint, state: Arc<State>) {
        if let Ok(mut entry) = self.entry.write() {
            *entry = Some(Entry { fingerprint, state });
        }
    }
}

/// Describe the canonical file, or `None` if anything about the store is not
/// exactly what the uncached read would accept.
#[cfg(unix)]
pub(super) fn fingerprint(directory: &Path) -> Option<Fingerprint> {
    use std::os::unix::fs::MetadataExt;

    use noko_fsafe::{check_owner_policy, current_euid};

    use super::{FILE, LOCK, PRIVATE_FILE, missing, open_root};

    let root = open_root(directory).ok()??;
    match root.stat_at(LOCK) {
        Ok(lock) => check_owner_policy(&lock.info, &PRIVATE_FILE, current_euid()).ok()?,
        Err(error) if missing(&error) => {}
        Err(_) => return None,
    }
    let info = root.stat_at(FILE).ok()?.info;
    check_owner_policy(&info, &PRIVATE_FILE, current_euid()).ok()?;
    // `FileInfo` carries no timestamps. Require both observations to name the
    // same object as the one admitted through the pinned directory.
    let metadata = std::fs::symlink_metadata(directory.join(FILE)).ok()?;
    if !metadata.is_file()
        || metadata.dev() != info.identity.dev
        || metadata.ino() != info.identity.ino
    {
        return None;
    }
    Some(Fingerprint {
        dev: metadata.dev(),
        ino: metadata.ino(),
        modified: (metadata.mtime(), metadata.mtime_nsec()),
        changed: (metadata.ctime(), metadata.ctime_nsec()),
        size: metadata.size(),
    })
}

#[cfg(not(unix))]
pub(super) fn fingerprint(_: &Path) -> Option<Fingerprint> {
    None
}

#[cfg(all(test, unix))]
mod tests;
