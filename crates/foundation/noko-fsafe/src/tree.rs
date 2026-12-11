use crate::{
    FaultPoint, FileInfo, FileKind, FsafeError, MAX_DIRECTORY_DEPTH, Root, TreeEntry, sys_unix,
    valid_component,
};
use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
use std::path::{Path, PathBuf};

pub(crate) fn entries(root: &Root) -> Result<Vec<String>, FsafeError> {
    'restart: loop {
        let dir = sys_unix::retry(|| Dir::read_from(&root.fd))
            .map_err(|e| sys_unix::error("read directory", "", e))?;
        let mut names = Vec::new();
        for entry in dir {
            let entry = match entry {
                Err(rustix::io::Errno::INTR) => continue 'restart,
                result => result.map_err(|e| sys_unix::error("read directory", "", e))?,
            };
            let name = entry
                .file_name()
                .to_str()
                .map_err(|_| FsafeError::InvalidPath)?;
            if name != "." && name != ".." {
                names.push(name.to_owned());
            }
        }
        names.sort();
        return Ok(names);
    }
}
/// Depth of a child directory of a directory at `depth`, refusing to exceed the limit.
pub(crate) fn child_depth(depth: usize) -> Result<usize, FsafeError> {
    if depth >= MAX_DIRECTORY_DEPTH {
        return Err(FsafeError::DepthExceeded);
    }
    Ok(depth + 1)
}
fn inspect(root: &Root, name: &str) -> Result<FileInfo, FsafeError> {
    let stat = sys_unix::retry(|| fs::statat(&root.fd, name, AtFlags::SYMLINK_NOFOLLOW))
        .map_err(|e| sys_unix::error("stat", name, e))?;
    let file_type = FileType::from_raw_mode(stat.st_mode);
    if file_type == FileType::Symlink {
        return Err(FsafeError::Symlink);
    }
    if file_type != FileType::Directory && file_type != FileType::RegularFile {
        return Err(FsafeError::SpecialFile);
    }
    let flags = if file_type == FileType::Directory {
        OFlags::DIRECTORY
    } else {
        OFlags::NONBLOCK
    };
    let fd = sys_unix::retry(|| {
        fs::openat(
            &root.fd,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | flags,
            Mode::empty(),
        )
    })
    .map_err(|e| sys_unix::error("open", name, e))?;
    let info = sys_unix::info(fd)?;
    if info.identity.dev != stat.st_dev as u64 || info.identity.ino != stat.st_ino as u64 {
        return Err(FsafeError::IdentityChanged);
    }
    if info.kind == FileKind::Special {
        return Err(FsafeError::SpecialFile);
    }
    Ok(info)
}
impl Root {
    /// Inventory regular files and directories without traversing symbolic links.
    pub fn inventory(&self) -> Result<Vec<TreeEntry>, FsafeError> {
        fn walk(
            root: &Root,
            prefix: &str,
            depth: usize,
            out: &mut Vec<TreeEntry>,
        ) -> Result<(), FsafeError> {
            for name in entries(root)? {
                let rel = if prefix.is_empty() {
                    name.clone()
                } else {
                    format!("{prefix}/{name}")
                };
                let info = inspect(root, &name)?;
                root.hook(
                    if info.kind == FileKind::Directory {
                        FaultPoint::ChildDirectory
                    } else {
                        FaultPoint::LeafFile
                    },
                    &rel,
                )?;
                out.push(TreeEntry {
                    path: rel.clone(),
                    info,
                });
                if info.kind == FileKind::Directory {
                    let next = child_depth(depth)?;
                    let child = root.open_dir(&name)?;
                    if child.identity() != info.identity {
                        return Err(FsafeError::IdentityChanged);
                    }
                    walk(&child, &rel, next, out)?;
                }
            }
            Ok(())
        }
        let mut out = Vec::new();
        walk(self, "", 0, &mut out)?;
        Ok(out)
    }
    /// Inventory at most `limit + 1` entries, skipping individual entries that race.
    /// Returns `None` when the limit is exceeded, including skipped entries. A tree that
    /// is too deep is an error rather than a skipped entry.
    pub fn inventory_bounded(&self, limit: usize) -> Result<Option<Vec<TreeEntry>>, FsafeError> {
        fn walk(
            root: &Root,
            prefix: &str,
            depth: usize,
            limit: usize,
            out: &mut Vec<TreeEntry>,
            seen: &mut usize,
        ) -> Result<(), FsafeError> {
            // Read at most one name past the remaining budget, then close the stream so
            // that recursion holds only one descriptor per level.
            let names = {
                let dir = sys_unix::retry(|| Dir::read_from(&root.fd))
                    .map_err(|e| sys_unix::error("read directory", prefix, e))?;
                let remaining = limit.saturating_sub(*seen);
                let mut names = Vec::new();
                for entry in dir {
                    let entry = entry.map_err(|e| sys_unix::error("read directory", prefix, e))?;
                    let name = entry.file_name();
                    if name.to_bytes() == b"." || name.to_bytes() == b".." {
                        continue;
                    }
                    names.push(name.to_owned());
                    if names.len() > remaining {
                        break;
                    }
                }
                names
            };
            for name in names {
                *seen = seen.saturating_add(1);
                if *seen > limit {
                    return Ok(());
                }
                let Ok(name) = name.to_str() else {
                    continue;
                };
                let rel = if prefix.is_empty() {
                    name.to_owned()
                } else {
                    format!("{prefix}/{name}")
                };
                let info = match inspect(root, name) {
                    Ok(info) => info,
                    Err(error) => {
                        eprintln!("file inventory skipped {rel}: {error}");
                        continue;
                    }
                };
                if let Err(error) = root.hook(
                    if info.kind == FileKind::Directory {
                        FaultPoint::ChildDirectory
                    } else {
                        FaultPoint::LeafFile
                    },
                    &rel,
                ) {
                    eprintln!("file inventory skipped {rel}: {error}");
                    continue;
                }
                out.push(TreeEntry {
                    path: rel.clone(),
                    info,
                });
                if info.kind == FileKind::Directory {
                    let next = child_depth(depth)?;
                    match root.open_dir(name) {
                        Ok(child) if child.identity() == info.identity => {
                            match walk(&child, &rel, next, limit, out, seen) {
                                Err(FsafeError::DepthExceeded) => {
                                    return Err(FsafeError::DepthExceeded);
                                }
                                Err(error) => eprintln!("file inventory skipped {rel}: {error}"),
                                Ok(()) => (),
                            }
                        }
                        Ok(_) => eprintln!("file inventory skipped {rel}: identity changed"),
                        Err(error) => eprintln!("file inventory skipped {rel}: {error}"),
                    }
                    if *seen > limit {
                        return Ok(());
                    }
                }
            }
            Ok(())
        }
        let mut out = Vec::new();
        let mut seen = 0;
        walk(self, "", 0, limit, &mut out, &mut seen)?;
        Ok((seen <= limit).then_some(out))
    }
    /// Remove all children while keeping the pinned directory.
    ///
    /// A failure, including [`FsafeError::DepthExceeded`], can leave a partly removed tree.
    pub fn remove_tree_contents(&self) -> Result<(), FsafeError> {
        self.remove_contents_at(0)
    }
    fn remove_contents_at(&self, depth: usize) -> Result<(), FsafeError> {
        for name in entries(self)? {
            let info = inspect(self, &name)?;
            if info.kind == FileKind::Directory {
                let next = child_depth(depth)?;
                self.hook(FaultPoint::ChildDirectory, &name)?;
                let child = self.open_dir(&name)?;
                if child.identity() != info.identity {
                    return Err(FsafeError::IdentityChanged);
                }
                child.remove_contents_at(next)?;
                let current = sys_unix::retry(|| {
                    fs::statat(&self.fd, name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                })
                .map_err(|e| sys_unix::error("stat", &name, e))?;
                if current.st_dev as u64 != info.identity.dev
                    || current.st_ino as u64 != info.identity.ino
                {
                    return Err(FsafeError::IdentityChanged);
                }
                sys_unix::retry(|| fs::unlinkat(&self.fd, name.as_str(), AtFlags::REMOVEDIR))
                    .map_err(|e| sys_unix::error("remove directory", &name, e))?;
            } else {
                self.hook(FaultPoint::LeafFile, &name)?;
                let current = sys_unix::retry(|| {
                    fs::statat(&self.fd, name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                })
                .map_err(|e| sys_unix::error("stat", &name, e))?;
                if current.st_dev as u64 != info.identity.dev
                    || current.st_ino as u64 != info.identity.ino
                    || FileType::from_raw_mode(current.st_mode) != FileType::RegularFile
                {
                    return Err(FsafeError::IdentityChanged);
                }
                sys_unix::retry(|| fs::unlinkat(&self.fd, name.as_str(), AtFlags::empty()))
                    .map_err(|e| sys_unix::error("remove file", &name, e))?;
            }
        }
        Ok(())
    }
    /// Remove write permission recursively from files and directories.
    pub fn seal_readonly(&self) -> Result<(), FsafeError> {
        self.seal_readonly_at(0)
    }
    fn seal_readonly_at(&self, depth: usize) -> Result<(), FsafeError> {
        for name in entries(self)? {
            let info = inspect(self, &name)?;
            if info.kind == FileKind::Directory {
                let next = child_depth(depth)?;
                let child = self.open_dir(&name)?;
                if child.identity() != info.identity {
                    return Err(FsafeError::IdentityChanged);
                }
                child.seal_readonly_at(next)?;
            } else {
                let fd = sys_unix::retry(|| {
                    fs::openat(
                        &self.fd,
                        name.as_str(),
                        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                        Mode::empty(),
                    )
                })
                .map_err(|e| sys_unix::error("open", &name, e))?;
                if sys_unix::info(&fd)?.identity != info.identity {
                    return Err(FsafeError::IdentityChanged);
                }
                sys_unix::retry(|| fs::fchmod(&fd, Mode::from_raw_mode((info.mode & !0o222) as _)))
                    .map_err(|e| sys_unix::error("chmod", &name, e))?;
            }
        }
        let info = sys_unix::info(&self.fd)?;
        sys_unix::retry(|| fs::fchmod(&self.fd, Mode::from_raw_mode((info.mode & !0o222) as _)))
            .map_err(|e| sys_unix::error("chmod directory", "", e))
    }
}
/// An owner-only temporary directory pinned to an identity.
pub struct Container {
    root: Root,
    parent: Root,
    name: String,
    path: PathBuf,
}
impl Container {
    /// Create a new container beneath a temporary directory.
    pub fn create(temp_dir: &Path, prefix: &str) -> Result<Self, FsafeError> {
        if !valid_component(prefix.as_bytes()) {
            return Err(FsafeError::InvalidPath);
        }
        let parent = Root::open(temp_dir, false, None)?;
        Self::create_under(parent, temp_dir, prefix)
    }
    /// Create a new container directly beneath a caller-pinned parent.
    pub fn create_at(parent: Root, prefix: &str) -> Result<Self, FsafeError> {
        Self::create_at_classified(parent, prefix).map_err(|error| match error {
            crate::ContainerCreateError::NoCreate(error)
            | crate::ContainerCreateError::Uncertain(error) => error,
        })
    }
    /// Create beneath a pinned parent, distinguishing pre-mutation failures.
    pub fn create_at_classified(
        parent: Root,
        prefix: &str,
    ) -> Result<Self, crate::ContainerCreateError> {
        if !valid_component(prefix.as_bytes()) {
            return Err(crate::ContainerCreateError::NoCreate(
                FsafeError::InvalidPath,
            ));
        }
        let path = parent
            .stable_path()
            .map_err(crate::ContainerCreateError::NoCreate)?;
        Self::create_under(parent, &path, prefix).map_err(crate::ContainerCreateError::Uncertain)
    }
    fn create_under(parent: Root, temp_dir: &Path, prefix: &str) -> Result<Self, FsafeError> {
        let name = format!("{prefix}{}", uuid::Uuid::new_v4().simple());
        sys_unix::retry(|| fs::mkdirat(&parent.fd, name.as_str(), Mode::from_raw_mode(0o700)))
            .map_err(|e| sys_unix::error("mkdir", &name, e))?;
        let entry =
            sys_unix::retry(|| fs::statat(&parent.fd, name.as_str(), AtFlags::SYMLINK_NOFOLLOW))
                .map_err(|e| sys_unix::error("stat container", &name, e))?;
        let root = parent.open_dir(&name)?;
        let info = sys_unix::info(&root.fd)?;
        if info.identity.dev != entry.st_dev as u64 || info.identity.ino != entry.st_ino as u64 {
            return Err(FsafeError::IdentityChanged);
        }
        crate::check_owner_policy(
            &info,
            &crate::OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            rustix::process::geteuid().as_raw(),
        )?;
        Ok(Self {
            root,
            parent,
            path: temp_dir.join(&name),
            name,
        })
    }
    /// Open an existing container whose name begins with the expected prefix.
    pub fn open(path: &Path, prefix: &str) -> Result<Self, FsafeError> {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or(FsafeError::InvalidPath)?;
        if !valid_component(prefix.as_bytes())
            || !name.starts_with(prefix)
            || name.len() != prefix.len() + 32
            || !name[prefix.len()..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(FsafeError::InvalidPath);
        }
        let parent = Root::open(path.parent().ok_or(FsafeError::InvalidPath)?, false, None)?;
        let root = parent.open_dir(name)?;
        crate::check_owner_policy(
            &sys_unix::info(&root.fd)?,
            &crate::OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            rustix::process::geteuid().as_raw(),
        )?;
        Ok(Self {
            root,
            parent,
            name: name.into(),
            path: path.to_owned(),
        })
    }
    /// Return the pinned root.
    #[must_use]
    pub fn root(&self) -> &Root {
        &self.root
    }
    /// Return the path originally used to open the container.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }
    /// Verify the container still occupies its original parent entry.
    pub fn require_identity(&self) -> Result<(), FsafeError> {
        self.root.hook(FaultPoint::BeforeVerification, &self.name)?;
        let stat = sys_unix::retry(|| {
            fs::statat(
                &self.parent.fd,
                self.name.as_str(),
                AtFlags::SYMLINK_NOFOLLOW,
            )
        })
        .map_err(|e| sys_unix::error("verify container", &self.name, e))?;
        let identity = self.root.identity();
        if stat.st_dev as u64 != identity.dev
            || stat.st_ino as u64 != identity.ino
            || FileType::from_raw_mode(stat.st_mode) != FileType::Directory
        {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
    /// Remove contents and the container after verifying its identity.
    pub fn destroy(self) -> Result<(), FsafeError> {
        self.require_identity()?;
        self.root.remove_tree_contents()?;
        self.require_identity()?;
        sys_unix::retry(|| fs::unlinkat(&self.parent.fd, self.name.as_str(), AtFlags::REMOVEDIR))
            .map_err(|e| sys_unix::error("remove container", &self.name, e))
    }
}
