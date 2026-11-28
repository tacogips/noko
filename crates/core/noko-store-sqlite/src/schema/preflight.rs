//! Pinned, non-mutating inspection of the database and its three sidecars.
use noko_session::store::StoreError;
use ring::digest::{Context, SHA256};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::{
    io::Read,
    os::fd::{AsFd, OwnedFd},
    path::Path,
};

const ENTRIES: [&str; 4] = [
    "runtime-message-log.sqlite",
    "runtime-message-log.sqlite-wal",
    "runtime-message-log.sqlite-shm",
    "runtime-message-log.sqlite-journal",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EntryFingerprint {
    pub(crate) device: u64,
    pub(crate) inode: u64,
    pub(crate) size: u64,
    pub(crate) digest: Vec<u8>,
}

/// A pinned root and content identities of the main database and its sidecars.
pub(crate) struct PinnedInspection {
    pub(crate) dir: OwnedFd,
    pub(crate) entries: [Option<EntryFingerprint>; 4],
}

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

impl PinnedInspection {
    pub(crate) fn open(path: &Path) -> Result<Self, StoreError> {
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
        let entries = inspect(&dir)?;
        Ok(Self { dir, entries })
    }
    pub(crate) fn verify_absent(&self) -> Result<(), StoreError> {
        if inspect(&self.dir)?.iter().all(Option::is_none) {
            Ok(())
        } else {
            Err(StoreError::ConcurrentProbeMutation)
        }
    }
    pub(crate) fn verify_unchanged(&self) -> Result<(), StoreError> {
        if self.entries == inspect(&self.dir)? {
            Ok(())
        } else {
            Err(StoreError::ConcurrentProbeMutation)
        }
    }
}

fn inspect(dir: impl AsFd) -> Result<[Option<EntryFingerprint>; 4], StoreError> {
    let mut result = [None, None, None, None];
    for (i, name) in ENTRIES.iter().enumerate() {
        let before = match fs::statat(&dir, *name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(rustix::io::Errno::NOENT) => continue,
            Err(e) => return Err(backend(e)),
        };
        if FileType::from_raw_mode(before.st_mode) != FileType::RegularFile {
            return Err(StoreError::Backend(format!(
                "invalid database entry: {name}"
            )));
        }
        let fd = fs::openat(
            &dir,
            *name,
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
        let after = fs::statat(&dir, *name, AtFlags::SYMLINK_NOFOLLOW).map_err(backend)?;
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
