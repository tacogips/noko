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

/// Reports whether a descriptor has an extended ACL. Unverifiable ACLs are errors.
pub fn has_extended_acl(fd: impl AsFd) -> Result<bool, FsafeError> {
    #[cfg(target_os = "macos")]
    {
        let reply = darwin_acl_reply::<256>(fd)?;
        Ok(reply.security.attr_length > 0 || reply.length as usize > 12)
    }
    #[cfg(target_os = "linux")]
    {
        let access = retry(|| fs::fgetxattr_query(&fd, "system.posix_acl_access"));
        let default = retry(|| fs::fgetxattr_query(&fd, "system.posix_acl_default"));
        crate::acl::classify_linux_posix_acl_results(access, default)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = fd;
        Err(FsafeError::Unsupported)
    }
}

/// Reports whether an immediate staging parent has a permitted ACL.
pub fn staging_parent_acl_safe(fd: impl AsFd) -> Result<bool, FsafeError> {
    #[cfg(target_os = "macos")]
    {
        let reply = darwin_acl_reply::<4084>(fd)?;
        if reply.security.attr_length == 0 && reply.length == 12 {
            return Ok(true);
        }
        Ok(crate::acl::darwin_extract_filesec_payload(
            reply.length,
            reply.security.attr_dataoffset,
            reply.security.attr_length,
            std::mem::size_of_val(&reply),
            &reply.tail,
        )
        .is_some_and(crate::acl::darwin_staging_parent_acl_safe_payload))
    }
    #[cfg(target_os = "linux")]
    {
        crate::acl::staging_parent_safe_from_has_acl(has_extended_acl(fd))
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = fd;
        Err(FsafeError::Unsupported)
    }
}

#[cfg(target_os = "macos")]
#[repr(C)]
struct DarwinAclReply<const N: usize> {
    length: u32,
    security: libc::attrreference_t,
    tail: [u8; N],
}

#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
fn darwin_acl_reply<const N: usize>(fd: impl AsFd) -> Result<DarwinAclReply<N>, FsafeError> {
    let mut attributes = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT as _,
        reserved: 0,
        commonattr: libc::ATTR_CMN_EXTENDED_SECURITY,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut reply = DarwinAclReply {
        length: 0,
        security: libc::attrreference_t {
            attr_dataoffset: 0,
            attr_length: 0,
        },
        tail: [0; N],
    };
    loop {
        // SAFETY: Both pointers refer to initialized, correctly aligned live objects; the buffer size matches reply, and fd remains borrowed for the call.
        let result = unsafe {
            libc::fgetattrlist(
                fd.as_fd().as_raw_fd(),
                (&mut attributes as *mut libc::attrlist).cast(),
                (&mut reply as *mut DarwinAclReply<N>).cast(),
                std::mem::size_of_val(&reply),
                libc::FSOPT_NOFOLLOW | libc::FSOPT_REPORT_FULLSIZE,
            )
        };
        if result == 0 {
            break;
        }
        let source = std::io::Error::last_os_error();
        if source.kind() != std::io::ErrorKind::Interrupted {
            return Err(FsafeError::Io {
                op: "fgetattrlist",
                path: String::new(),
                source,
            });
        }
    }
    if reply.length < 12 {
        return Err(FsafeError::Io {
            op: "fgetattrlist",
            path: String::new(),
            source: std::io::Error::new(std::io::ErrorKind::InvalidData, "short ACL reply"),
        });
    }
    Ok(reply)
}

pub(crate) fn sync_fd(fd: impl AsFd, mode: crate::SyncMode, path: &str) -> Result<(), FsafeError> {
    #[cfg(target_vendor = "apple")]
    if mode == crate::SyncMode::FullBarrier {
        match retry(|| fs::fcntl_fullfsync(&fd)) {
            Ok(()) => return Ok(()),
            Err(e)
                if e == rustix::io::Errno::NOTSUP
                    || e == rustix::io::Errno::INVAL
                    || e == rustix::io::Errno::OPNOTSUPP => {}
            Err(e) => return Err(error("full sync", path, e)),
        }
    }
    let _ = mode;
    retry(|| fs::fsync(&fd)).map_err(|e| error("sync", path, e))
}
