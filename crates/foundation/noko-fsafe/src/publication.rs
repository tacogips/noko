//! Exclusive publication from a held source descriptor.
use crate::{FsafeError, Root, split_leaf, sys_unix};
use rustix::fs;
#[cfg(target_os = "linux")]
use rustix::fs::{AtFlags, Mode, OFlags};
use std::io::Write;
#[cfg(target_os = "linux")]
use std::os::fd::AsRawFd;

impl Root {
    /// Publish bytes exclusively under this pinned directory, syncing the result.
    /// Unsupported filesystems fail without falling back to a named hard link.
    pub fn publish_seed(&self, name: &str, bytes: &[u8]) -> Result<(), FsafeError> {
        let (parent, leaf) = split_leaf(name)?;
        if !parent.is_empty() {
            return Err(FsafeError::InvalidPath);
        }
        let source = create_source(self)?;
        let mut source = std::fs::File::from(source);
        source.write_all(bytes).map_err(|source| FsafeError::Io {
            op: "write seed",
            path: leaf.clone(),
            source,
        })?;
        source.sync_all().map_err(|source| FsafeError::Io {
            op: "sync seed",
            path: leaf.clone(),
            source,
        })?;
        #[cfg(target_os = "macos")]
        sys_unix::retry(|| fs::fcntl_fullfsync(&source))
            .map_err(|e| sys_unix::error("full sync seed", &leaf, e))?;
        publish(self, &source, &leaf)?;
        sys_unix::retry(|| fs::fsync(&self.fd))
            .map_err(|e| sys_unix::error("sync seed directory", &leaf, e))
    }
}

#[cfg(target_os = "linux")]
fn create_source(root: &Root) -> Result<std::os::fd::OwnedFd, FsafeError> {
    sys_unix::retry(|| {
        fs::openat(
            &root.fd,
            ".",
            OFlags::TMPFILE | OFlags::RDWR | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )
    })
    .map_err(|e| sys_unix::error("create anonymous seed", "", e))
}

#[cfg(target_os = "macos")]
fn create_source(root: &Root) -> Result<std::os::fd::OwnedFd, FsafeError> {
    let scratch = std::path::Path::new("/private/tmp");
    // The fixed path has root-owned, non-writable ancestors and a sticky,
    // root-owned scratch directory. Never consult ambient TMPDIR.
    for (path, mode) in [("/", 0o755), ("/private", 0o755), ("/private/tmp", 0o1777)] {
        let dir = Root::open(std::path::Path::new(path), true, None)?;
        let info = sys_unix::info(&dir.fd)?;
        if info.kind != crate::FileKind::Directory || info.uid != 0 || info.mode & 0o7777 != mode {
            return Err(FsafeError::IdentityChanged);
        }
    }
    let pinned = Root::open(scratch, true, None)?;
    if sys_unix::info(&pinned.fd)?.identity.dev != sys_unix::info(&root.fd)?.identity.dev {
        return Err(FsafeError::Unsupported);
    }
    let file = tempfile::tempfile_in(scratch).map_err(|source| FsafeError::Io {
        op: "create anonymous seed",
        path: String::new(),
        source,
    })?;
    let info = sys_unix::info(&file)?;
    let current = Root::open(scratch, true, None)?;
    if current.identity() != pinned.identity()
        || info.identity.dev != sys_unix::info(&root.fd)?.identity.dev
        || info.kind != crate::FileKind::Regular
        || info.uid != rustix::process::geteuid().as_raw()
        || info.mode & 0o7777 != 0o600
        || info.nlink != 0
    {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(file.into())
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn create_source(_root: &Root) -> Result<std::os::fd::OwnedFd, FsafeError> {
    Err(FsafeError::Unsupported)
}

#[cfg(target_os = "linux")]
fn publish(root: &Root, source: &std::fs::File, leaf: &str) -> Result<(), FsafeError> {
    let path = format!("/proc/self/fd/{}", source.as_raw_fd());
    sys_unix::retry(|| {
        fs::linkat(
            fs::CWD,
            path.as_str(),
            &root.fd,
            leaf,
            AtFlags::SYMLINK_FOLLOW,
        )
    })
    .map_err(|e| sys_unix::error("publish seed", leaf, e))
}

#[cfg(target_os = "macos")]
fn publish(root: &Root, source: &std::fs::File, leaf: &str) -> Result<(), FsafeError> {
    sys_unix::retry(|| fs::fclonefileat(source, &root.fd, leaf, fs::CloneFlags::NOOWNERCOPY))
        .map_err(|e| match e {
            rustix::io::Errno::XDEV | rustix::io::Errno::NOTSUP => FsafeError::Unsupported,
            _ => sys_unix::error("publish seed", leaf, e),
        })
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn publish(_root: &Root, _source: &std::fs::File, _leaf: &str) -> Result<(), FsafeError> {
    Err(FsafeError::Unsupported)
}

#[cfg(all(test, any(target_os = "linux", target_os = "macos")))]
mod tests {
    use super::*;
    use std::io::Write;

    #[cfg(target_os = "macos")]
    #[test]
    fn anonymous_source_is_private_unlinked_and_on_root_device() {
        let temp = tempfile::tempdir().unwrap();
        let root = Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let source = create_source(&root).unwrap();
        let info = sys_unix::info(&source).unwrap();
        assert_eq!(info.kind, crate::FileKind::Regular);
        assert_eq!(info.identity.dev, root.identity().dev);
        assert_eq!(info.uid, rustix::process::geteuid().as_raw());
        assert_eq!(info.mode & 0o7777, 0o600);
        assert_eq!(info.nlink, 0);
        assert_eq!(info.size, 0);
    }

    #[test]
    fn publication_uses_pinned_root_and_refuses_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let root_path = temp.path().canonicalize().unwrap().join("root");
        std::fs::create_dir(&root_path).unwrap();
        let root = Root::open(&root_path, true, None).unwrap();
        let original = temp.path().canonicalize().unwrap().join("original");
        std::fs::rename(&root_path, &original).unwrap();
        std::fs::create_dir(&root_path).unwrap();
        root.publish_seed("seed", b"held").unwrap();
        assert_eq!(std::fs::read(original.join("seed")).unwrap(), b"held");
        assert!(!root_path.join("seed").exists());
        assert!(matches!(
            root.publish_seed("seed", b"replacement"),
            Err(FsafeError::AlreadyExists)
        ));
        assert_eq!(std::fs::read(original.join("seed")).unwrap(), b"held");
    }

    #[test]
    fn publication_reads_only_the_held_source() {
        let temp = tempfile::tempdir().unwrap();
        let root = Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let mut source = std::fs::File::from(create_source(&root).unwrap());
        source.write_all(b"held").unwrap();
        source.sync_all().unwrap();
        std::fs::write(temp.path().join("substitute"), b"foreign").unwrap();
        publish(&root, &source, "seed").unwrap();
        assert_eq!(std::fs::read(temp.path().join("seed")).unwrap(), b"held");
        assert_eq!(
            std::fs::read(temp.path().join("substitute")).unwrap(),
            b"foreign"
        );
    }
}
