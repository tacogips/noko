//! Unsupported-platform stubs for the shared WAL operating-system bridge.
use std::fs::File;
use std::io;
use std::path::Path;
use std::ptr::NonNull;

fn unsupported<T>() -> io::Result<T> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "shared WAL is unavailable on this platform",
    ))
}

/// A shared mapping, unavailable on this platform.
pub struct SharedMapping {
    _private: (),
}

impl SharedMapping {
    /// Returns an unsupported-platform error.
    pub fn map<T>(_fd: T, _offset: u64, _len: usize) -> io::Result<Self> {
        unsupported()
    }
    /// This method cannot be reached because mappings cannot be constructed.
    pub fn ptr(&self) -> NonNull<u8> {
        unreachable!("shared mappings are unsupported")
    }
    /// This method cannot be reached because mappings cannot be constructed.
    pub fn len(&self) -> usize {
        0
    }
    /// This method cannot be reached because mappings cannot be constructed.
    pub fn is_empty(&self) -> bool {
        true
    }
}

/// Returns an unsupported-platform error.
pub fn open_nofollow(_path: &Path, _write: bool, _create: bool) -> io::Result<File> {
    unsupported()
}
/// Returns an unsupported-platform error.
pub fn full_fsync(_file: &File) -> io::Result<()> {
    unsupported()
}
/// Returns an unsupported-platform error.
pub fn byte_lock<T>(
    _fd: T,
    _offset: u64,
    _exclusive: bool,
    _blocking: bool,
    _ofd: bool,
) -> io::Result<bool> {
    unsupported()
}
/// Returns an unsupported-platform error.
pub fn byte_unlock<T>(_fd: T, _offset: u64, _ofd: bool) -> io::Result<()> {
    unsupported()
}
