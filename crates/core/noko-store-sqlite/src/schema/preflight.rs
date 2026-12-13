//! Pinned, non-mutating inspection of the database and its four sidecars.
#![forbid(unsafe_code)]
use crate::error::backend;
use noko_session::store::StoreError;
use ring::digest::{Context, SHA256};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::{
    io::Read,
    os::fd::{AsFd, OwnedFd},
    path::Path,
};

/// Position of the legacy SQLite `-shm` wal-index in [`PinnedInspection::names`].
pub(crate) const SHM_INDEX: usize = 2;
/// Position of the rollback `-journal` in [`PinnedInspection::names`].
pub(crate) const JOURNAL_INDEX: usize = 3;
/// Position of the Turso `-tshm` shared WAL index in [`PinnedInspection::names`].
pub(crate) const TSHM_INDEX: usize = 4;
/// Number of pinned entries: `[main, -wal, -shm, -journal, -tshm]`.
pub(crate) const ENTRY_COUNT: usize = 5;

/// Whether an entry is pinned by identity only.
///
/// Shared-memory indexes are rewritten in place by every live connection and
/// carry process-scoped `fcntl` byte locks, so they are never opened or read:
/// they are pinned by `lstat` identity (`size == 0`, empty `digest`).
pub(crate) fn identity_only(index: usize) -> bool {
    index == SHM_INDEX || index == TSHM_INDEX
}

/// Identity of one entry. For content-pinned entries the size and the SHA-256
/// of the content are pinned as well; identity-only entries keep `size == 0`
/// and an empty `digest`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EntryFingerprint {
    pub(crate) device: u64,
    pub(crate) inode: u64,
    pub(crate) size: u64,
    pub(crate) digest: Vec<u8>,
}

/// A pinned root and identities of the main database and its sidecars.
pub(crate) struct PinnedInspection {
    pub(crate) dir: OwnedFd,
    pub(crate) names: [String; ENTRY_COUNT],
    pub(crate) entries: [Option<EntryFingerprint>; ENTRY_COUNT],
    content: bool,
}

impl PinnedInspection {
    /// Pin the root and the content of the main database, `-wal`, and `-journal`.
    ///
    /// Opens descriptors on the main database inode; callers must hold the
    /// admission gate and know that no admitted database is live in-process.
    pub(crate) fn open_file(path: &Path, name: &str) -> Result<Self, StoreError> {
        Self::open(path, name, true)
    }

    /// Pin the root and every entry by `lstat` identity only, opening no entry.
    pub(crate) fn open_identity(path: &Path, name: &str) -> Result<Self, StoreError> {
        Self::open(path, name, false)
    }

    fn open(path: &Path, name: &str, content: bool) -> Result<Self, StoreError> {
        let mut components = Path::new(name).components();
        if name.contains('\0')
            || name.contains('/')
            || !matches!(components.next(), Some(std::path::Component::Normal(_)))
            || components.next().is_some()
        {
            return Err(StoreError::Backend("invalid database filename".into()));
        }
        let names = [
            name.to_owned(),
            format!("{name}-wal"),
            format!("{name}-shm"),
            format!("{name}-journal"),
            format!("{name}-tshm"),
        ];
        let root = noko_fsafe::Root::open(path, true, None).map_err(backend)?;
        let dir = fs::open(
            path,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(backend)?;
        let stat = fs::fstat(&dir).map_err(backend)?;
        let identity = root.identity();
        if stat.st_dev as u64 != identity.dev || stat.st_ino as u64 != identity.ino {
            return Err(StoreError::ConcurrentProbeMutation);
        }
        let entries = inspect(&dir, &names, content)?;
        Ok(Self {
            dir,
            names,
            entries,
            content,
        })
    }

    pub(crate) fn verify_absent(&self) -> Result<(), StoreError> {
        if inspect(&self.dir, &self.names, false)?
            .iter()
            .all(Option::is_none)
        {
            Ok(())
        } else {
            Err(StoreError::ConcurrentProbeMutation)
        }
    }

    pub(crate) fn verify_unchanged(&self) -> Result<(), StoreError> {
        if self.entries == inspect(&self.dir, &self.names, self.content)? {
            Ok(())
        } else {
            Err(StoreError::ConcurrentProbeMutation)
        }
    }

    /// Device and inode of the pinned main database.
    pub(crate) fn main_dev_ino(&self) -> Option<(u64, u64)> {
        self.entries[0].as_ref().map(|e| (e.device, e.inode))
    }
}

fn inspect(
    dir: impl AsFd,
    names: &[String; ENTRY_COUNT],
    content: bool,
) -> Result<[Option<EntryFingerprint>; ENTRY_COUNT], StoreError> {
    let mut result = [None, None, None, None, None];
    for (i, name) in names.iter().enumerate() {
        let before = match fs::statat(&dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(rustix::io::Errno::NOENT) => continue,
            Err(e) => return Err(backend(e)),
        };
        if FileType::from_raw_mode(before.st_mode) != FileType::RegularFile {
            return Err(StoreError::Backend(format!(
                "invalid database entry: {name}"
            )));
        }
        if !content || identity_only(i) {
            // Pin which file it is, not what it holds. Shared-memory indexes are
            // rewritten in place by live connections and are rebuilt from the
            // WAL; opening them would also release process-scoped locks.
            result[i] = Some(EntryFingerprint {
                device: before.st_dev as u64,
                inode: before.st_ino as u64,
                size: 0,
                digest: Vec::new(),
            });
            continue;
        }
        let fd = fs::openat(
            &dir,
            name.as_str(),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(backend)?;
        let opened = fs::fstat(&fd).map_err(backend)?;
        if opened.st_dev != before.st_dev
            || opened.st_ino != before.st_ino
            || opened.st_size != before.st_size
        {
            return Err(StoreError::ConcurrentProbeMutation);
        }
        let mut file = std::fs::File::from(fd);
        let mut hash = Context::new(&SHA256);
        let mut buffer = [0_u8; 16384];
        loop {
            let n = file.read(&mut buffer).map_err(backend)?;
            if n == 0 {
                break;
            }
            hash.update(&buffer[..n]);
        }
        let after = fs::statat(&dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
        if after.st_dev != before.st_dev
            || after.st_ino != before.st_ino
            || after.st_size != before.st_size
        {
            return Err(StoreError::ConcurrentProbeMutation);
        }
        result[i] = Some(EntryFingerprint {
            device: before.st_dev as u64,
            inode: before.st_ino as u64,
            size: before.st_size as u64,
            digest: hash.finish().as_ref().to_vec(),
        });
    }
    Ok(result)
}

#[cfg(test)]
mod tests;
