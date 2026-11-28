use crate::{FileInfo, FileKind, FsafeError, Identity};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags, RenameFlags};
use std::{
    os::fd::{AsFd, AsRawFd},
    path::PathBuf,
};

pub(crate) fn retry<T>(
    mut operation: impl FnMut() -> rustix::io::Result<T>,
) -> rustix::io::Result<T> {
    loop {
        match operation() {
            Err(rustix::io::Errno::INTR) => continue,
            result => return result,
        }
    }
}
pub(crate) fn error(op: &'static str, path: &str, e: rustix::io::Errno) -> FsafeError {
    match e {
        rustix::io::Errno::LOOP => FsafeError::Symlink,
        rustix::io::Errno::EXIST => FsafeError::AlreadyExists,
        _ => FsafeError::Io {
            op,
            path: path.into(),
            source: e.into(),
        },
    }
}
pub(crate) fn info(fd: impl AsFd) -> Result<FileInfo, FsafeError> {
    let s = retry(|| fs::fstat(&fd)).map_err(|e| error("fstat", "", e))?;
    let kind = match FileType::from_raw_mode(s.st_mode) {
        FileType::RegularFile => FileKind::Regular,
        FileType::Directory => FileKind::Directory,
        FileType::Symlink => FileKind::Symlink,
        _ => FileKind::Special,
    };
    Ok(FileInfo {
        kind,
        size: s.st_size as u64,
        mode: s.st_mode as u32,
        uid: s.st_uid,
        nlink: s.st_nlink as u64,
        identity: Identity {
            dev: s.st_dev as u64,
            ino: s.st_ino as u64,
        },
    })
}
pub(crate) fn open_dir(fd: impl AsFd, name: &str) -> Result<std::os::fd::OwnedFd, FsafeError> {
    let result = retry(|| {
        fs::openat(
            &fd,
            name,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
    });
    match result {
        Ok(fd) => Ok(fd),
        Err(e) => {
            if let Ok(s) = retry(|| fs::statat(&fd, name, AtFlags::SYMLINK_NOFOLLOW))
                && FileType::from_raw_mode(s.st_mode) == FileType::Symlink
            {
                return Err(FsafeError::Symlink);
            }
            Err(error("open directory", name, e))
        }
    }
}
pub(crate) fn rename_exclusive(
    old: impl AsFd,
    from: &str,
    new: impl AsFd,
    to: &str,
) -> Result<(), FsafeError> {
    #[cfg(any(target_os = "linux", target_vendor = "apple"))]
    {
        retry(|| fs::renameat_with(&old, from, &new, to, RenameFlags::NOREPLACE))
            .map_err(|e| error("rename", to, e))
    }
    #[cfg(not(any(target_os = "linux", target_vendor = "apple")))]
    {
        let _ = (old, from, new, to);
        Err(FsafeError::Unsupported)
    }
}
#[allow(unsafe_code)]
pub(crate) fn fd_path(fd: impl AsFd) -> Result<PathBuf, FsafeError> {
    #[cfg(target_os = "linux")]
    {
        std::fs::read_link(format!("/proc/self/fd/{}", fd.as_fd().as_raw_fd())).map_err(|source| {
            FsafeError::Io {
                op: "read fd path",
                path: String::new(),
                source,
            }
        })
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::ffi::OsStringExt;
        let mut buf = vec![0u8; libc::PATH_MAX as usize];
        loop {
            // SAFETY: F_GETPATH writes at most PATH_MAX bytes to the valid buffer for this live descriptor.
            let result =
                unsafe { libc::fcntl(fd.as_fd().as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) };
            if result >= 0 {
                break;
            }
            let source = std::io::Error::last_os_error();
            if source.kind() != std::io::ErrorKind::Interrupted {
                return Err(FsafeError::Io {
                    op: "read fd path",
                    path: String::new(),
                    source,
                });
            }
        }
        let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
        buf.truncate(end);
        Ok(PathBuf::from(std::ffi::OsString::from_vec(buf)))
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = fd;
        Err(FsafeError::Unsupported)
    }
}
