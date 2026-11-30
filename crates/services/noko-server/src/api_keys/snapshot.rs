//! Read immutable copies or snapshots held under an existing store lock.

use std::path::Path;

use noko_fsafe::Root;

use super::{ApiKeyError, LOCK, State, StoreLock, missing, open_root, read, unavailable};

pub(super) fn read_snapshot(path: &Path) -> Result<Option<State>, ApiKeyError> {
    let Some(root) = open_root(path)? else {
        return Ok(None);
    };
    for _ in 0..4 {
        if let Some(lock) = existing_lock(&root)? {
            let state = read(&root)?;
            lock.require_current(&root)?;
            require_same_root(path, &root)?;
            return Ok(state);
        }
        let state = read(&root)?;
        // Writers create the persistent lock before changing the JSON. If it
        // appeared during this copied-snapshot read, retry under the lock.
        match root.stat_at(LOCK) {
            Ok(_) => {}
            Err(error) if missing(&error) => {
                require_same_root(path, &root)?;
                return Ok(state);
            }
            Err(error) => return Err(unavailable(error)),
        }
    }
    Err(ApiKeyError::Unavailable)
}

fn require_same_root(path: &Path, root: &Root) -> Result<(), ApiKeyError> {
    let current = open_root(path)?.ok_or(ApiKeyError::Unavailable)?;
    if current.identity() != root.identity() {
        return Err(ApiKeyError::Unavailable);
    }
    Ok(())
}

#[cfg(unix)]
fn existing_lock(root: &Root) -> Result<Option<StoreLock>, ApiKeyError> {
    use std::{fs::File, os::unix::fs::MetadataExt};

    use noko_flock::LockMode;
    use noko_fsafe::{check_owner_policy, current_euid};
    use rustix::fs::{Mode, OFlags, open, openat};

    use super::{PRIVATE_FILE, acquire_lock};

    let expected = match root.stat_at(LOCK) {
        Ok(stat) => stat.info,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(unavailable(error)),
    };
    check_owner_policy(&expected, &PRIVATE_FILE, current_euid()).map_err(unavailable)?;

    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let directory = root.stable_path().map_err(unavailable)?;
    let directory = open(directory, flags | OFlags::DIRECTORY, Mode::empty())
        .map(File::from)
        .map_err(|_| ApiKeyError::Unavailable)?;
    let info = directory.metadata().map_err(|_| ApiKeyError::Unavailable)?;
    let identity = root.identity();
    if info.dev() != identity.dev || info.ino() != identity.ino {
        return Err(ApiKeyError::Unavailable);
    }

    let file = openat(&directory, LOCK, flags | OFlags::NONBLOCK, Mode::empty())
        .map(File::from)
        .map_err(|_| ApiKeyError::Unavailable)?;
    let info = file.metadata().map_err(|_| ApiKeyError::Unavailable)?;
    if info.dev() != expected.identity.dev || info.ino() != expected.identity.ino {
        return Err(ApiKeyError::Unavailable);
    }
    acquire_lock(root, file, expected.identity, LockMode::Shared).map(Some)
}

#[cfg(not(unix))]
fn existing_lock(_: &Root) -> Result<Option<StoreLock>, ApiKeyError> {
    Err(ApiKeyError::Unavailable)
}
