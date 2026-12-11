use crate::{
    FaultHooks, FaultPoint, FileKind, FsafeError, Identity, OwnerCheck, split_leaf, split_rel,
    sys_unix,
};
use rustix::fs::{self, AtFlags, Mode, OFlags};
use std::{
    io::{Read, Seek, SeekFrom, Write},
    os::fd::{AsFd, BorrowedFd, OwnedFd},
    path::{Component, Path, PathBuf},
    sync::Arc,
};

/// A directory held by a file descriptor, preventing replacement during relative walks.
pub struct Root {
    pub(crate) fd: OwnedFd,
    identity: Identity,
    pub(crate) hooks: Option<Arc<dyn FaultHooks>>,
}

impl AsFd for Root {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}

impl Root {
    /// Open a pinned directory; strict mode rejects symbolic links in every component.
    pub fn open(
        path: &Path,
        strict_no_symlink: bool,
        hooks: Option<Arc<dyn FaultHooks>>,
    ) -> Result<Self, FsafeError> {
        if path.as_os_str().is_empty() {
            return Err(FsafeError::InvalidPath);
        }
        let fd = if strict_no_symlink {
            let start = if path.is_absolute() { "/" } else { "." };
            let mut fd = sys_unix::retry(|| {
                fs::open(
                    start,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            })
            .map_err(|e| sys_unix::error("open root", start, e))?;
            for c in path.components() {
                match c {
                    Component::RootDir | Component::CurDir => (),
                    Component::Normal(n) => {
                        let n = n.to_str().ok_or(FsafeError::InvalidPath)?;
                        fd = sys_unix::open_dir(&fd, n)?;
                    }
                    _ => return Err(FsafeError::InvalidPath),
                }
            }
            fd
        } else {
            sys_unix::retry(|| {
                fs::open(
                    path,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            })
            .map_err(|e| sys_unix::error("open root", &path.to_string_lossy(), e))?
        };
        Self::from_fd(fd, hooks)
    }
    pub(crate) fn from_fd(
        fd: OwnedFd,
        hooks: Option<Arc<dyn FaultHooks>>,
    ) -> Result<Self, FsafeError> {
        let identity = sys_unix::info(&fd)?.identity;
        Ok(Self {
            fd,
            identity,
            hooks,
        })
    }
    /// Return the pinned identity.
    #[must_use]
    pub fn identity(&self) -> Identity {
        self.identity
    }
    /// Verify the descriptor still names the pinned object.
    pub fn require_identity(&self) -> Result<(), FsafeError> {
        if sys_unix::info(&self.fd)?.identity == self.identity {
            Ok(())
        } else {
            Err(FsafeError::IdentityChanged)
        }
    }
    /// Check whether the pinned directory resides on a read-only mount.
    #[cfg(target_os = "macos")]
    pub fn is_read_only_mount(&self) -> Result<bool, FsafeError> {
        let stat = fs::fstatfs(&self.fd).map_err(|e| sys_unix::error("stat filesystem", "", e))?;
        Ok(stat.f_flags & libc::MNT_RDONLY as u32 != 0)
    }
    /// Resolve the descriptor's current path.
    pub fn stable_path(&self) -> Result<PathBuf, FsafeError> {
        sys_unix::fd_path(&self.fd)
    }
    /// Walk to a directory without following links.
    pub fn open_dir(&self, rel: &str) -> Result<Self, FsafeError> {
        let components = split_rel(rel)?;
        let mut fd = sys_unix::retry(|| rustix::io::fcntl_dupfd_cloexec(&self.fd, 0))
            .map_err(|e| sys_unix::error("duplicate", rel, e))?;
        for c in components {
            fd = sys_unix::open_dir(&fd, &c)?;
        }
        Self::from_fd(fd, self.hooks.clone())
    }
    pub(crate) fn hook(&self, point: FaultPoint, rel: &str) -> Result<(), FsafeError> {
        if let Some(hooks) = &self.hooks {
            hooks.at(point, rel)?;
        }
        Ok(())
    }
    /// Read a bounded regular file without following a link or blocking on a FIFO.
    pub fn read_file(&self, rel: &str, max_bytes: u64) -> Result<Vec<u8>, FsafeError> {
        let (file, _) = self.open_bounded_regular_file(rel, max_bytes)?;
        let mut bytes = Vec::new();
        file.take(max_bytes.saturating_add(1))
            .read_to_end(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read",
                path: rel.into(),
                source,
            })?;
        if bytes.len() as u64 > max_bytes {
            return Err(FsafeError::TooLarge);
        }
        Ok(bytes)
    }

    /// Read at most `max_bytes` from the end of a no-follow regular file.
    /// The boolean indicates that the first returned line is incomplete.
    pub fn read_file_tail(&self, rel: &str, max_bytes: u64) -> Result<(Vec<u8>, bool), FsafeError> {
        let (mut file, size) = self.open_bounded_regular_file(rel, u64::MAX)?;
        let start = size.saturating_sub(max_bytes);
        let seek_to = start.saturating_sub(1);
        file.seek(SeekFrom::Start(seek_to))
            .map_err(|source| FsafeError::Io {
                op: "seek",
                path: rel.into(),
                source,
            })?;
        let mut bytes = Vec::new();
        file.take(size - seek_to)
            .read_to_end(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read",
                path: rel.into(),
                source,
            })?;
        let partial = if start > 0 && !bytes.is_empty() {
            bytes.remove(0) != b'\n'
        } else {
            false
        };
        Ok((bytes, partial))
    }

    /// Open an executable regular file without following links.
    pub fn open_executable_descriptor(&self, rel: &str) -> Result<(OwnedFd, Identity), FsafeError> {
        let (file, _) = self.open_bounded_regular_file(rel, 512 * 1024 * 1024)?;
        let info = sys_unix::info(&file)?;
        if info.mode & 0o111 == 0 {
            return Err(FsafeError::PermissiveMode);
        }
        Ok((file.into(), info.identity))
    }

    /// Open a fresh read-only descriptor for a bounded, single-link pinned file.
    pub fn open_readonly_descriptor_at_identity(
        &self,
        rel: &str,
        max_bytes: u64,
        expected: Identity,
    ) -> Result<OwnedFd, FsafeError> {
        let (file, _) = self.open_bounded_regular_file(rel, max_bytes)?;
        let info = sys_unix::info(&file)?;
        if info.identity != expected {
            return Err(FsafeError::IdentityChanged);
        }
        if info.nlink != 1 {
            return Err(FsafeError::HardLinked);
        }
        Ok(file.into())
    }

    /// Open an existing private regular file for descriptor-bound child output.
    pub fn open_private_writable_descriptor(&self, rel: &str) -> Result<OwnedFd, FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        let fd = sys_unix::retry(|| {
            fs::openat(
                &parent.fd,
                leaf.as_str(),
                OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
                Mode::empty(),
            )
        })
        .map_err(|e| sys_unix::error("open", rel, e))?;
        let info = sys_unix::info(&fd)?;
        crate::check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
            crate::current_euid(),
        )?;
        Ok(fd)
    }

    /// Return the size of a bounded regular file from its opened, no-follow descriptor.
    pub fn regular_file_len(&self, rel: &str, max_bytes: u64) -> Result<u64, FsafeError> {
        self.open_bounded_regular_file(rel, max_bytes)
            .map(|(_, size)| size)
    }

    /// Admit a single-link, current-user output through one no-follow descriptor.
    pub fn read_admitted_output(&self, rel: &str, max_bytes: u64) -> Result<Vec<u8>, FsafeError> {
        let (file, _) = self.open_bounded_regular_file(rel, max_bytes)?;
        let info = sys_unix::info(&file)?;
        if info.uid != crate::current_euid() {
            return Err(FsafeError::NotOwner);
        }
        if info.nlink != 1 {
            return Err(FsafeError::HardLinked);
        }
        let mut bytes = Vec::new();
        file.take(max_bytes.saturating_add(1))
            .read_to_end(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read",
                path: rel.into(),
                source,
            })?;
        if bytes.len() as u64 > max_bytes {
            return Err(FsafeError::TooLarge);
        }
        Ok(bytes)
    }

    /// Open a pinned, no-follow regular file with reads limited to its opened size.
    ///
    /// The identity and size are taken from the opened descriptor. Subsequent
    /// path replacement does not change the reader, and file growth cannot
    /// increase the number of bytes it yields.
    pub fn open_bounded_reader(
        &self,
        rel: &str,
        max_bytes: u64,
    ) -> Result<(Box<dyn Read + Send>, Identity, u64), FsafeError> {
        let (file, size) = self.open_bounded_regular_file(rel, max_bytes)?;
        let identity = sys_unix::info(&file)?.identity;
        Ok((Box::new(file.take(size)), identity, size))
    }

    fn open_bounded_regular_file(
        &self,
        rel: &str,
        max_bytes: u64,
    ) -> Result<(std::fs::File, u64), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        self.hook(FaultPoint::BeforeLeafOpen, rel)?;
        let fd = sys_unix::retry(|| {
            fs::openat(
                &parent.fd,
                leaf.as_str(),
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
        })
        .map_err(|e| sys_unix::error("open file", rel, e))?;
        let info = sys_unix::info(&fd)?;
        match info.kind {
            FileKind::Regular => (),
            FileKind::Symlink => return Err(FsafeError::Symlink),
            FileKind::Directory => return Err(FsafeError::NotRegular),
            FileKind::Special => return Err(FsafeError::SpecialFile),
        }
        if info.size > max_bytes {
            return Err(FsafeError::TooLarge);
        }
        Ok((fd.into(), info.size))
    }
    /// Read a bounded file after checking ownership, permissions, and link count on its descriptor.
    pub fn read_file_checked(
        &self,
        rel: &str,
        max_bytes: u64,
        check: &OwnerCheck,
    ) -> Result<Vec<u8>, FsafeError> {
        self.read_pinned_file(rel, max_bytes, Some(check), None, false)
            .map(|v| v.0)
    }
    /// Read a bounded, single-link regular file only if its open descriptor
    /// matches an independently admitted identity.
    pub fn read_file_at_identity(
        &self,
        rel: &str,
        max_bytes: u64,
        expected: Identity,
    ) -> Result<Vec<u8>, FsafeError> {
        self.read_pinned_file(rel, max_bytes, None, Some(expected), false)
            .map(|v| v.0)
    }
    pub(crate) fn read_pinned_file(
        &self,
        rel: &str,
        max_bytes: u64,
        check: Option<&OwnerCheck>,
        expected: Option<Identity>,
        reject_acl: bool,
    ) -> Result<(Vec<u8>, Identity), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        self.hook(FaultPoint::BeforeLeafOpen, rel)?;
        let fd = sys_unix::retry(|| {
            fs::openat(
                &parent.fd,
                leaf.as_str(),
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
        })
        .map_err(|e| sys_unix::error("open file", rel, e))?;
        let info = sys_unix::info(&fd)?;
        if let Some(check) = check {
            crate::check_owner_policy(&info, check, rustix::process::geteuid().as_raw())?;
        }
        if reject_acl && sys_unix::has_extended_acl(&fd)? {
            return Err(FsafeError::PermissiveMode);
        }
        if let Some(expected) = expected {
            if info.identity != expected {
                return Err(FsafeError::IdentityChanged);
            }
            match info.kind {
                FileKind::Regular if info.nlink == 1 => {}
                FileKind::Regular => return Err(FsafeError::HardLinked),
                FileKind::Directory => return Err(FsafeError::NotRegular),
                FileKind::Symlink => return Err(FsafeError::Symlink),
                FileKind::Special => return Err(FsafeError::SpecialFile),
            }
        }
        if info.size > max_bytes {
            return Err(FsafeError::TooLarge);
        }
        let mut bytes = Vec::new();
        std::fs::File::from(fd)
            .take(max_bytes.saturating_add(1))
            .read_to_end(&mut bytes)
            .map_err(|source| FsafeError::Io {
                op: "read",
                path: rel.into(),
                source,
            })?;
        if bytes.len() as u64 > max_bytes {
            return Err(FsafeError::TooLarge);
        }
        Ok((bytes, info.identity))
    }
    /// Unlink a leaf relative to its pinned parent without following symbolic links.
    pub fn remove_file(&self, rel: &str) -> Result<(), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        self.hook(FaultPoint::BeforeLeafOpen, rel)?;
        sys_unix::retry(|| fs::unlinkat(&parent.fd, leaf.as_str(), AtFlags::empty()))
            .map_err(|e| sys_unix::error("unlink", rel, e))
    }
    /// Atomically replace a regular destination using a same-directory temporary file.
    pub fn write_atomic(&self, rel: &str, data: &[u8], mode: u32) -> Result<(), FsafeError> {
        self.write_atomic_impl(rel, data, mode, false)
    }
    /// Write atomically only if the newly created file has no extended ACL.
    /// The ACL is checked on the descriptor before the first write.
    pub fn write_atomic_without_acl(
        &self,
        rel: &str,
        data: &[u8],
        mode: u32,
    ) -> Result<(), FsafeError> {
        self.write_atomic_impl(rel, data, mode, true)
    }
    fn write_atomic_impl(
        &self,
        rel: &str,
        data: &[u8],
        mode: u32,
        require_no_acl: bool,
    ) -> Result<(), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        self.hook(FaultPoint::BeforeLeafOpen, rel)?;
        match sys_unix::retry(|| fs::statat(&parent.fd, leaf.as_str(), AtFlags::SYMLINK_NOFOLLOW)) {
            Ok(stat) => match fs::FileType::from_raw_mode(stat.st_mode) {
                fs::FileType::Symlink => return Err(FsafeError::Symlink),
                fs::FileType::RegularFile => (),
                fs::FileType::Directory => return Err(FsafeError::NotRegular),
                _ => return Err(FsafeError::SpecialFile),
            },
            Err(rustix::io::Errno::NOENT) => (),
            Err(e) => return Err(sys_unix::error("stat destination", rel, e)),
        }
        let temp = format!(".noko-{}", uuid::Uuid::new_v4());
        let fd = sys_unix::retry(|| {
            fs::openat(
                &parent.fd,
                temp.as_str(),
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::from_raw_mode((mode & 0o777) as _),
            )
        })
        .map_err(|e| sys_unix::error("create temp", rel, e))?;
        let mut file = std::fs::File::from(fd);
        let result = (|| {
            if require_no_acl && sys_unix::has_extended_acl(&file)? {
                return Err(FsafeError::PermissiveMode);
            }
            file.write_all(data).map_err(|source| FsafeError::Io {
                op: "write",
                path: rel.into(),
                source,
            })?;
            sys_unix::retry(|| fs::fsync(&file)).map_err(|e| sys_unix::error("sync", rel, e))?;
            self.hook(FaultPoint::AfterTempWrite, rel)?;
            self.hook(FaultPoint::BeforeRename, rel)?;
            sys_unix::retry(|| fs::renameat(&parent.fd, temp.as_str(), &parent.fd, leaf.as_str()))
                .map_err(|e| sys_unix::error("rename", rel, e))?;
            self.hook(FaultPoint::AfterRename, rel)?;
            self.hook(FaultPoint::BeforeDirSync, rel)?;
            sys_unix::retry(|| fs::fsync(&parent.fd))
                .map_err(|e| sys_unix::error("sync directory", rel, e))?;
            Ok(())
        })();
        if result.is_err() {
            let _ = sys_unix::retry(|| fs::unlinkat(&parent.fd, temp.as_str(), AtFlags::empty()));
        }
        result
    }
    /// Rename without replacing an existing destination.
    pub fn rename_exclusive(&self, from_rel: &str, to_rel: &str) -> Result<(), FsafeError> {
        let (from_dir, from) = split_leaf(from_rel)?;
        let (to_dir, to) = split_leaf(to_rel)?;
        let a = self.open_dir(&from_dir)?;
        let b = self.open_dir(&to_dir)?;
        sys_unix::rename_exclusive(&a.fd, &from, &b.fd, &to)
    }
}

#[cfg(test)]
mod tests {
    use super::Root;
    use rustix::io::{FdFlags, fcntl_getfd};

    #[test]
    fn bounded_reader_pins_identity_and_original_length() {
        use std::io::{Read, Write};
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("file");
        std::fs::write(&path, b"abc").unwrap();
        std::fs::hard_link(&path, temp.path().join("alias")).unwrap();
        symlink("file", temp.path().join("link")).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let (mut reader, identity, size) = root.open_bounded_reader("file", 3).unwrap();
        let (_, alias_identity, _) = root.open_bounded_reader("alias", 3).unwrap();
        assert_eq!(identity, alias_identity);
        assert_eq!(size, 3);
        assert!(root.open_bounded_reader("file", 2).is_err());
        assert!(root.open_bounded_reader("link", 3).is_err());
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"def")
            .unwrap();
        std::fs::rename(&path, temp.path().join("old")).unwrap();
        std::fs::write(&path, b"replacement").unwrap();
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"abc");
    }

    #[test]
    fn identity_checked_descriptor_rejects_unsafe_inputs() {
        use std::os::unix::fs::symlink;
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("file");
        std::fs::write(&path, b"abc").unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let identity = root.stat_at("file").unwrap().info.identity;
        assert!(
            root.open_readonly_descriptor_at_identity("file", 3, identity)
                .is_ok()
        );
        assert!(
            root.open_readonly_descriptor_at_identity("file", 2, identity)
                .is_err()
        );
        symlink("file", temp.path().join("link")).unwrap();
        assert!(
            root.open_readonly_descriptor_at_identity("link", 3, identity)
                .is_err()
        );
        std::fs::hard_link(&path, temp.path().join("hard")).unwrap();
        assert!(
            root.open_readonly_descriptor_at_identity("file", 3, identity)
                .is_err()
        );
        std::fs::remove_file(temp.path().join("hard")).unwrap();
        std::fs::rename(&path, temp.path().join("old")).unwrap();
        std::fs::write(&path, b"xyz").unwrap();
        assert!(
            root.open_readonly_descriptor_at_identity("file", 3, identity)
                .is_err()
        );
    }

    #[test]
    fn tail_is_bounded_and_identifies_only_partial_leading_lines() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        std::fs::write(temp.path().join("log"), b"abc\ndef\nghi\n").unwrap();
        symlink("log", temp.path().join("link")).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        assert_eq!(
            root.read_file_tail("log", 8).unwrap(),
            (b"def\nghi\n".to_vec(), false)
        );
        assert_eq!(
            root.read_file_tail("log", 7).unwrap(),
            (b"ef\nghi\n".to_vec(), true)
        );
        assert_eq!(
            root.read_file_tail("log", 100).unwrap(),
            (b"abc\ndef\nghi\n".to_vec(), false)
        );
        assert!(root.read_file_tail("link", 8).is_err());
    }

    #[test]
    fn checked_read_enforces_file_policy_and_size() {
        use crate::{FsafeError, OwnerCheck};
        use std::os::unix::fs::{PermissionsExt, symlink};

        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("file");
        std::fs::write(&path, b"secret").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let check = OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        };
        assert_eq!(
            root.read_file_checked("file", 6, &check).unwrap(),
            b"secret"
        );
        assert!(matches!(
            root.read_file_checked("file", 5, &check),
            Err(FsafeError::TooLarge)
        ));
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(matches!(
            root.read_file_checked("file", 6, &check),
            Err(FsafeError::PermissiveMode)
        ));
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::hard_link(&path, temp.path().join("hard")).unwrap();
        assert!(matches!(
            root.read_file_checked("file", 6, &check),
            Err(FsafeError::HardLinked)
        ));
        symlink("file", temp.path().join("link")).unwrap();
        assert!(matches!(
            root.read_file_checked("link", 6, &check),
            Err(FsafeError::Symlink)
        ));
    }

    #[test]
    fn an_identity_bound_read_refuses_a_replacement_before_reading() {
        use crate::FsafeError;

        let temp = tempfile::tempdir().unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        root.write_atomic("credential", b"fixture", 0o400).unwrap();
        let identity = root.stat_at("credential").unwrap().info.identity;
        assert_eq!(
            root.read_file_at_identity("credential", 7, identity)
                .unwrap(),
            b"fixture"
        );
        root.rename_at("credential", "original").unwrap();
        root.write_atomic("credential", b"replacement", 0o400)
            .unwrap();
        // Identity rejection takes precedence over inspecting the replacement's bytes or size.
        assert!(matches!(
            root.read_file_at_identity("credential", 0, identity),
            Err(FsafeError::IdentityChanged)
        ));
    }

    #[test]
    fn remove_file_is_relative_and_never_removes_directories() {
        use crate::FsafeError;
        let temp = tempfile::tempdir().unwrap();
        std::fs::write(temp.path().join("file"), b"x").unwrap();
        std::fs::create_dir(temp.path().join("dir")).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        root.remove_file("file").unwrap();
        assert!(!temp.path().join("file").exists());
        assert!(root.remove_file("dir").is_err());
        assert!(temp.path().join("dir").is_dir());
        assert!(matches!(
            root.remove_file("../file"),
            Err(FsafeError::InvalidPath)
        ));
    }

    #[test]
    fn open_dir_preserves_cloexec() {
        let temp = tempfile::tempdir().unwrap();
        std::fs::create_dir(temp.path().join("sub")).unwrap();
        let root = Root::open(temp.path(), false, None).unwrap();
        let same = root.open_dir("").unwrap();
        let nested = root.open_dir("sub").unwrap();
        for dir in [&root, &same, &nested] {
            assert!(fcntl_getfd(&dir.fd).unwrap().contains(FdFlags::CLOEXEC));
        }
    }
}
