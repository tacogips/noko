//! Bounded callers can stream a checked regular leaf without following a replacement.

use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use std::{
    fs::{File, Metadata, OpenOptions},
    io,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
};

fn map_io<T>(result: io::Result<T>, op: &'static str, leaf: &str) -> Result<T, FsafeError> {
    result.map_err(|source| FsafeError::Io {
        op,
        path: leaf.to_owned(),
        source,
    })
}

pub(crate) struct CheckedFile {
    pub(crate) file: File,
    expected: StatInfo,
    changed: (i64, i64),
}

impl CheckedFile {
    pub(crate) fn open(parent: &Root, leaf: &str, expected: StatInfo) -> Result<Self, FsafeError> {
        if !noko_fsafe::valid_component(leaf.as_bytes()) {
            return Err(FsafeError::InvalidPath);
        }
        if expected.info.kind != FileKind::Regular {
            return Err(FsafeError::NotRegular);
        }
        if parent.stat_at(leaf)? != expected {
            return Err(FsafeError::IdentityChanged);
        }
        let path = parent.stable_path()?.join(leaf);
        // Use standard File I/O and symbolic Unix flags. A leaf substituted
        // between stat and open must neither follow a link nor block on a FIFO.
        let flags = rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
        let file = map_io(
            OpenOptions::new()
                .read(true)
                .custom_flags(flags.bits() as i32)
                .open(path),
            "open checked file",
            leaf,
        )?;
        let metadata = map_io(file.metadata(), "inspect checked descriptor", leaf)?;
        let result = Self {
            file,
            expected,
            changed: (metadata.ctime(), metadata.ctime_nsec()),
        };
        result.verify(parent, leaf)?;
        Ok(result)
    }

    pub(crate) fn size(&self) -> u64 {
        self.expected.info.size
    }

    pub(crate) fn verify(&self, parent: &Root, leaf: &str) -> Result<(), FsafeError> {
        let metadata = map_io(self.file.metadata(), "inspect checked descriptor", leaf)?;
        if !same_file(&metadata, self.expected)
            || (metadata.ctime(), metadata.ctime_nsec()) != self.changed
            || parent.stat_at(leaf)? != self.expected
        {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

pub(crate) fn same_file(metadata: &Metadata, expected: StatInfo) -> bool {
    let info = expected.info;
    metadata.is_file()
        && metadata.dev() == info.identity.dev
        && metadata.ino() == info.identity.ino
        && metadata.len() == info.size
        && metadata.mode() == info.mode
        && metadata.uid() == info.uid
        && metadata.nlink() == info.nlink
        && i128::from(metadata.mtime()) * 1_000_000_000 + i128::from(metadata.mtime_nsec())
            == expected.mtime_ns
}
