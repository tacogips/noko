//! Isolated copy used for WAL and rollback-journal admission probes.
use super::preflight::PinnedInspection;
use noko_session::store::StoreError;
use ring::{
    digest::{Context, SHA256},
    rand::{SecureRandom, SystemRandom},
};
use rustix::fs::{self, Mode, OFlags};
use std::{
    io::{Read, Write},
    path::PathBuf,
};

const ENTRIES: [&str; 4] = [
    "runtime-message-log.sqlite",
    "runtime-message-log.sqlite-wal",
    "runtime-message-log.sqlite-shm",
    "runtime-message-log.sqlite-journal",
];
fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Owns a private SQLite recovery workspace outside the live store.
pub(crate) struct StagedCopy {
    pub(crate) main: PathBuf,
    dir: PathBuf,
}
impl StagedCopy {
    pub(crate) fn create(pinned: &PinnedInspection) -> Result<Self, StoreError> {
        let mut random = [0_u8; 16];
        SystemRandom::new()
            .fill(&mut random)
            .map_err(|_| StoreError::Backend("cannot allocate private probe directory".into()))?;
        let name = random
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        let tmp_root = PathBuf::from("/tmp")
            .canonicalize()
            .unwrap_or_else(|_| PathBuf::from("/tmp"));
        let dir = tmp_root.join(format!("noko-schema-{name}"));
        fs::mkdir(&dir, Mode::from_raw_mode(0o700)).map_err(backend)?;
        let copy = Self {
            main: dir.join(ENTRIES[0]),
            dir,
        };
        for (index, name) in ENTRIES.iter().enumerate() {
            let Some(expected) = &pinned.entries[index] else {
                continue;
            };
            let fd = fs::openat(
                &pinned.dir,
                *name,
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
            let output_fd = fs::open(
                copy.dir.join(name),
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::from_raw_mode(0o600),
            )
            .map_err(backend)?;
            let mut input = std::fs::File::from(fd);
            let mut output = std::fs::File::from(output_fd);
            let mut digest = Context::new(&SHA256);
            let mut buffer = [0_u8; 16384];
            let mut size = 0_u64;
            loop {
                let n = input.read(&mut buffer).map_err(backend)?;
                if n == 0 {
                    break;
                }
                output.write_all(&buffer[..n]).map_err(backend)?;
                digest.update(&buffer[..n]);
                size += n as u64;
            }
            if size != expected.size || digest.finish().as_ref() != expected.digest.as_slice() {
                return Err(StoreError::ConcurrentProbeMutation);
            }
        }
        pinned.verify_unchanged()?;
        Ok(copy)
    }
}
impl Drop for StagedCopy {
    fn drop(&mut self) {
        for name in ENTRIES {
            let _ = std::fs::remove_file(self.dir.join(name));
        }
        let _ = std::fs::remove_dir(&self.dir);
    }
}
