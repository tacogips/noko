//! Audited Unix primitives for shared WAL files.
use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::ptr::NonNull;

/// Opens a regular file without following a final-component symbolic link.
pub fn open_nofollow(path: &Path, write: bool, create: bool) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(write)
        .create(create)
        // NONBLOCK prevents a malicious FIFO from blocking before the fstat check.
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "not a regular file",
        ));
    }
    Ok(file)
}

/// Reports whether a no-follow open failed because the leaf is a symlink.
pub fn is_symlink_error(error: &io::Error) -> bool {
    error.raw_os_error() == Some(libc::ELOOP)
}

/// Requests the strongest available full file synchronization.
#[allow(unsafe_code)]
pub fn full_fsync(file: &File) -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        // SAFETY: fcntl receives a live file descriptor and the argument-free F_FULLFSYNC command.
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_FULLFSYNC) } == -1 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    file.sync_all()
}

/// Attempts a process-scoped whole-file lock compatible with Turso UnixIO.
pub fn file_lock(file: &File, exclusive: bool) -> io::Result<()> {
    use rustix::fs::FlockOperation;
    let operation = if exclusive {
        FlockOperation::NonBlockingLockExclusive
    } else {
        FlockOperation::NonBlockingLockShared
    };
    rustix::fs::fcntl_lock(file.as_fd(), operation).map_err(io::Error::from)
}

/// Releases a process-scoped whole-file lock.
pub fn file_unlock(file: &File) -> io::Result<()> {
    rustix::fs::fcntl_lock(file.as_fd(), rustix::fs::FlockOperation::NonBlockingUnlock)
        .map_err(io::Error::from)
}

fn lock_command(blocking: bool, ofd: bool) -> io::Result<libc::c_int> {
    if ofd {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        return Ok(if blocking {
            libc::F_OFD_SETLKW
        } else {
            libc::F_OFD_SETLK
        });
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "OFD locks unavailable",
        ));
    }
    Ok(if blocking {
        libc::F_SETLKW
    } else {
        libc::F_SETLK
    })
}

#[allow(unsafe_code)]
fn set_lock(
    fd: BorrowedFd<'_>,
    offset: u64,
    kind: libc::c_short,
    blocking: bool,
    ofd: bool,
) -> io::Result<bool> {
    let offset = libc::off_t::try_from(offset)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "lock offset overflow"))?;
    // SAFETY: zeroed is a valid starting representation for flock; all relevant fields are assigned below.
    let mut lock: libc::flock = unsafe { std::mem::zeroed() };
    lock.l_type = kind;
    lock.l_whence = libc::SEEK_SET as libc::c_short;
    lock.l_start = offset;
    lock.l_len = 1;
    let command = lock_command(blocking, ofd)?;
    retry_lock(blocking, || {
        // SAFETY: fd is borrowed and live, command expects a pointer to this initialized flock.
        if unsafe { libc::fcntl(fd.as_raw_fd(), command, &lock) } != -1 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    })
}

fn retry_lock(blocking: bool, mut acquire: impl FnMut() -> io::Result<()>) -> io::Result<bool> {
    loop {
        match acquire() {
            Ok(()) => return Ok(true),
            Err(err) if blocking && err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err)
                if !blocking
                    && matches!(err.raw_os_error(), Some(libc::EACCES) | Some(libc::EAGAIN)) =>
            {
                return Ok(false);
            }
            Err(err) => return Err(err),
        }
    }
}

/// Acquires a single-byte shared or exclusive lock, returning false on contention.
pub fn byte_lock(
    fd: BorrowedFd<'_>,
    offset: u64,
    exclusive: bool,
    blocking: bool,
    ofd: bool,
) -> io::Result<bool> {
    set_lock(
        fd,
        offset,
        if exclusive {
            libc::F_WRLCK as _
        } else {
            libc::F_RDLCK as _
        },
        blocking,
        ofd,
    )
}

/// Releases a single-byte lock.
pub fn byte_unlock(fd: BorrowedFd<'_>, offset: u64, ofd: bool) -> io::Result<()> {
    set_lock(fd, offset, libc::F_UNLCK as _, false, ofd).map(|_| ())
}

/// A shared mapping; callers must synchronize accesses and avoid truncating its backing file.
pub struct SharedMapping {
    base: NonNull<u8>,
    mapped_len: usize,
    delta: usize,
    len: usize,
}

// SAFETY: this type owns the mapping; users accessing its raw pointer are responsible for synchronization.
#[allow(unsafe_code)]
unsafe impl Send for SharedMapping {}
// SAFETY: no safe method dereferences the mapped memory, and raw pointer access requires caller synchronization.
#[allow(unsafe_code)]
unsafe impl Sync for SharedMapping {}

impl SharedMapping {
    /// Maps a nonempty byte range, including offsets that are not page-aligned.
    #[allow(unsafe_code)]
    pub fn map(fd: BorrowedFd<'_>, offset: u64, len: usize) -> io::Result<Self> {
        if len == 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "empty mapping"));
        }
        // SAFETY: sysconf with _SC_PAGESIZE requires no pointer arguments.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        let page = u64::try_from(page)
            .ok()
            .filter(|p| *p > 0)
            .ok_or_else(|| io::Error::other("invalid page size"))?;
        let aligned = offset - offset % page;
        let delta = usize::try_from(offset - aligned)
            .map_err(|_| io::Error::other("mapping offset overflow"))?;
        let mapped_len = len
            .checked_add(delta)
            .ok_or_else(|| io::Error::other("mapping length overflow"))?;
        let aligned = libc::off_t::try_from(aligned)
            .map_err(|_| io::Error::other("mapping offset overflow"))?;
        // SAFETY: descriptor is valid; mmap checks size, offset and access permissions. No memory is dereferenced here.
        let ptr = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                mapped_len,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                fd.as_raw_fd(),
                aligned,
            )
        };
        if ptr == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        let Some(base) = NonNull::new(ptr.cast::<u8>()) else {
            // SAFETY: ptr and mapped_len are the successful mapping just returned by mmap.
            unsafe {
                libc::munmap(ptr, mapped_len);
            }
            return Err(io::Error::other("null mapping"));
        };
        Ok(Self {
            base,
            mapped_len,
            delta,
            len,
        })
    }

    /// Returns the requested range's starting address.
    #[allow(unsafe_code)]
    pub fn ptr(&self) -> NonNull<u8> {
        // SAFETY: delta is within the allocation returned by mmap, as checked during construction.
        unsafe { NonNull::new_unchecked(self.base.as_ptr().add(self.delta)) }
    }
    /// Returns the requested range length.
    pub fn len(&self) -> usize {
        self.len
    }
    /// Reports whether the requested range is empty.
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
}

#[allow(unsafe_code)]
impl Drop for SharedMapping {
    fn drop(&mut self) {
        // SAFETY: base and mapped_len identify the live mmap owned exclusively by this object.
        unsafe {
            libc::munmap(self.base.as_ptr().cast(), self.mapped_len);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::AsFd;
    use std::os::unix::fs::symlink;

    #[test]
    fn blocking_lock_retries_interruption() {
        let mut calls = 0;
        let acquired = retry_lock(true, || {
            calls += 1;
            if calls == 1 {
                Err(io::Error::from(io::ErrorKind::Interrupted))
            } else {
                Ok(())
            }
        })
        .unwrap();
        assert!(acquired);
        assert_eq!(calls, 2);
    }

    #[test]
    fn rejects_symlink_and_directory() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("file");
        File::create(&file).unwrap();
        let link = dir.path().join("link");
        symlink(&file, &link).unwrap();
        assert_eq!(
            open_nofollow(&link, true, false)
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ELOOP)
        );
        assert!(open_nofollow(dir.path(), false, false).is_err());
    }

    #[test]
    #[allow(unsafe_code)]
    fn rejects_fifo_without_blocking() {
        use std::os::unix::ffi::OsStrExt;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("fifo");
        let name = std::ffi::CString::new(path.as_os_str().as_bytes()).unwrap();
        // SAFETY: name is a valid NUL-terminated path and mode is a valid permission mask.
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        assert_eq!(
            open_nofollow(&path, false, false).unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
    }

    #[test]
    fn mapping_and_lock_roundtrip() {
        let file = tempfile::tempfile().unwrap();
        file.set_len(8192).unwrap();
        for offset in [0, 7] {
            let mapping = SharedMapping::map(file.as_fd(), offset, 16).unwrap();
            assert_eq!(mapping.len(), 16);
            assert!(!mapping.is_empty());
        }
        assert!(byte_lock(file.as_fd(), 4, true, false, false).unwrap());
        byte_unlock(file.as_fd(), 4, false).unwrap();
        full_fsync(&file).unwrap();
    }

    #[test]
    fn whole_file_lock_conflicts_across_processes() {
        const CHILD_PATH: &str = "NOKO_SHARED_WAL_LOCK_TEST_PATH";
        if let Some(path) = std::env::var_os(CHILD_PATH) {
            let file = OpenOptions::new()
                .read(true)
                .write(true)
                .open(path)
                .unwrap();
            let error = file_lock(&file, true).unwrap_err();
            assert!(matches!(
                error.raw_os_error(),
                Some(libc::EACCES) | Some(libc::EAGAIN)
            ));
            return;
        }
        let file = tempfile::NamedTempFile::new().unwrap();
        file_lock(file.as_file(), true).unwrap();
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("shared_wal::tests::whole_file_lock_conflicts_across_processes")
            .env(CHILD_PATH, file.path())
            .status()
            .unwrap();
        assert!(status.success());
        file_unlock(file.as_file()).unwrap();
    }
}
