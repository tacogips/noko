use crate::{
    FaultPoint, FileInfo, FileKind, FsafeError, Identity, MAX_DIRECTORY_DEPTH, Root, StatInfo,
    SyncMode, split_leaf, sys_unix, tree,
};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::os::fd::OwnedFd;

// `Stat` field widths and signedness differ between supported Unix platforms.
#[allow(clippy::unnecessary_cast)]
fn stat_info(s: &fs::Stat) -> StatInfo {
    let kind = match FileType::from_raw_mode(s.st_mode) {
        FileType::RegularFile => FileKind::Regular,
        FileType::Directory => FileKind::Directory,
        FileType::Symlink => FileKind::Symlink,
        _ => FileKind::Special,
    };
    StatInfo {
        info: FileInfo {
            kind,
            size: s.st_size as u64,
            mode: s.st_mode as u32,
            uid: s.st_uid,
            nlink: s.st_nlink as u64,
            identity: Identity {
                dev: s.st_dev as u64,
                ino: s.st_ino,
            },
        },
        mtime_ns: i128::from(s.st_mtime) * 1_000_000_000 + i128::from(s.st_mtime_nsec),
    }
}
fn opened(root: &Root, name: &str, info: FileInfo) -> Result<OwnedFd, FsafeError> {
    match info.kind {
        FileKind::Symlink => return Err(FsafeError::Symlink),
        FileKind::Special => return Err(FsafeError::SpecialFile),
        _ => (),
    }
    let extra = if info.kind == FileKind::Directory {
        OFlags::DIRECTORY
    } else {
        OFlags::NONBLOCK
    };
    let fd = sys_unix::retry(|| {
        fs::openat(
            &root.fd,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | extra,
            Mode::empty(),
        )
    })
    .map_err(|e| sys_unix::error("open", name, e))?;
    let got = sys_unix::info(&fd)?;
    if got.identity != info.identity || got.kind != info.kind {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(fd)
}
fn chmod(fd: &impl std::os::fd::AsFd, mode: u32, path: &str) -> Result<(), FsafeError> {
    sys_unix::retry(|| fs::fchmod(fd, Mode::from_raw_mode(mode as _)))
        .map_err(|e| sys_unix::error("chmod", path, e))
}
impl Root {
    /// Check whether this pinned directory may host sensitive staging.
    pub fn staging_parent_acl_safe(&self) -> Result<bool, FsafeError> {
        sys_unix::staging_parent_acl_safe(&self.fd)
    }
    /// Check for extended ACLs on this pinned directory.
    pub fn has_extended_acl(&self) -> Result<bool, FsafeError> {
        sys_unix::has_extended_acl(&self.fd)
    }
    /// Inspect a regular file and enforce an ACL-free descriptor.
    pub fn stat_regular_without_acl(&self, rel: &str) -> Result<FileInfo, FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        let info = parent.stat_at(&leaf)?.info;
        if info.kind != FileKind::Regular {
            return Err(FsafeError::NotRegular);
        }
        let fd = opened(&parent, &leaf, info)?;
        if sys_unix::has_extended_acl(&fd)? {
            return Err(FsafeError::PermissiveMode);
        }
        sys_unix::info(fd)
    }
    /// Open or create a lock file without replacing its inode.
    pub fn open_lock_file(
        &self,
        rel: &str,
        mode: u32,
    ) -> Result<(std::fs::File, FileInfo), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        let fd = sys_unix::retry(|| {
            fs::openat(
                &parent.fd,
                leaf.as_str(),
                OFlags::CREATE
                    | OFlags::RDWR
                    | OFlags::NOFOLLOW
                    | OFlags::CLOEXEC
                    | OFlags::NONBLOCK,
                Mode::from_raw_mode((mode & 0o777) as _),
            )
        })
        .map_err(|e| {
            if e == rustix::io::Errno::ISDIR {
                FsafeError::NotRegular
            } else {
                sys_unix::error("open lock", rel, e)
            }
        })?;
        let info = sys_unix::info(&fd)?;
        if info.kind != FileKind::Regular {
            return Err(FsafeError::NotRegular);
        }
        Ok((fd.into(), info))
    }
    /// Inspect an entry without following symbolic links.
    pub fn stat_at(&self, rel: &str) -> Result<StatInfo, FsafeError> {
        let s = if rel.is_empty() {
            sys_unix::retry(|| fs::fstat(&self.fd))
        } else {
            let (parent, leaf) = split_leaf(rel)?;
            let parent = self.open_dir(&parent)?;
            sys_unix::retry(|| fs::statat(&parent.fd, leaf.as_str(), AtFlags::SYMLINK_NOFOLLOW))
        }
        .map_err(|e| sys_unix::error("stat", rel, e))?;
        Ok(stat_info(&s))
    }
    /// List sorted UTF-8 child names.
    pub fn names_at(&self, rel: &str) -> Result<Vec<String>, FsafeError> {
        tree::entries(&self.open_dir(rel)?)
    }
    /// Create a directory below the pinned root.
    pub fn mkdir_at(&self, rel: &str, mode: u32) -> Result<(), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        sys_unix::retry(|| {
            fs::mkdirat(
                &parent.fd,
                leaf.as_str(),
                Mode::from_raw_mode((mode & 0o777) as _),
            )
        })
        .map_err(|e| sys_unix::error("mkdir", rel, e))
    }
    /// Unlink an entry without following it.
    pub fn unlink_at(&self, rel: &str) -> Result<(), FsafeError> {
        self.remove_file(rel)
    }
    /// Remove only a still-bound, private, owner-only empty directory.
    pub fn remove_private_empty_dir_at(
        &self,
        rel: &str,
        identity: Identity,
    ) -> Result<(), FsafeError> {
        let (parent, leaf) = split_leaf(rel)?;
        let parent = self.open_dir(&parent)?;
        let stat = parent.stat_at(&leaf)?.info;
        if stat.identity != identity {
            return Err(FsafeError::IdentityChanged);
        }
        crate::check_owner_policy(
            &stat,
            &crate::OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            crate::current_euid(),
        )?;
        sys_unix::retry(|| fs::unlinkat(&parent.fd, leaf.as_str(), AtFlags::REMOVEDIR))
            .map_err(|e| sys_unix::error("remove empty directory", rel, e))
    }
    /// Rename between pinned parent directories.
    pub fn rename_at(&self, from_rel: &str, to_rel: &str) -> Result<(), FsafeError> {
        let (a, from) = split_leaf(from_rel)?;
        let (b, to) = split_leaf(to_rel)?;
        let a = self.open_dir(&a)?;
        let b = self.open_dir(&b)?;
        self.hook(FaultPoint::BeforeRename, from_rel)?;
        sys_unix::retry(|| fs::renameat(&a.fd, from.as_str(), &b.fd, to.as_str()))
            .map_err(|e| sys_unix::error("rename", from_rel, e))?;
        self.hook(FaultPoint::AfterRename, to_rel)
    }
    /// Sync the root directory.
    pub fn sync_dir(&self, mode: SyncMode) -> Result<(), FsafeError> {
        sys_unix::sync_fd(&self.fd, mode, "")
    }
    /// Sync regular files and directories bottom-up.
    pub fn sync_tree(&self, rel: &str, mode: SyncMode) -> Result<(), FsafeError> {
        if rel.is_empty() {
            return sync_dir_tree(self, mode, 0);
        }
        let (p, n) = split_leaf(rel)?;
        let parent = self.open_dir(&p)?;
        let info = parent.stat_at(&n)?.info;
        let fd = opened(&parent, &n, info)?;
        if info.kind == FileKind::Directory {
            sync_dir_tree(&Root::from_fd(fd, self.hooks.clone())?, mode, 0)
        } else {
            sys_unix::sync_fd(&fd, mode, rel)
        }
    }
    /// Copy a directory tree without following links.
    pub fn copy_tree(
        &self,
        src_rel: &str,
        dst_root: &Root,
        dst_rel: &str,
    ) -> Result<(), FsafeError> {
        let source = self.open_dir(src_rel)?;
        let (parent, _) = split_leaf(dst_rel)?;
        let destination_parent = dst_root.open_dir(&parent)?;
        reject_source_ancestor(&source, &destination_parent)?;
        dst_root.mkdir_at(dst_rel, 0o700)?;
        let destination = dst_root.open_dir(dst_rel)?;
        copy_dir(&source, &destination, "", destination.identity(), 0)?;
        chmod(
            &destination.fd,
            sys_unix::info(&source.fd)?.mode & 0o777,
            dst_rel,
        )
    }
    /// Seal a tree for read-only execution.
    pub fn seal_execution_readonly(&self, rel: &str) -> Result<(), FsafeError> {
        if rel.is_empty() {
            return seal_dir(self, 0);
        }
        let (p, n) = split_leaf(rel)?;
        let parent = self.open_dir(&p)?;
        let info = parent.stat_at(&n)?.info;
        let fd = opened(&parent, &n, info)?;
        if info.kind == FileKind::Directory {
            seal_dir(&Root::from_fd(fd, self.hooks.clone())?, 0)
        } else {
            chmod(&fd, if info.mode & 0o100 != 0 { 0o500 } else { 0o400 }, rel)
        }
    }
    /// Remove an owner-sealed tree without traversing symbolic links.
    pub fn remove_sealed_tree(&self, rel: &str) -> Result<(), FsafeError> {
        let (p, n) = split_leaf(rel)?;
        let parent = self.open_dir(&p)?;
        remove_entry(&parent, &n, 0)
    }
}
fn sync_dir_tree(root: &Root, mode: SyncMode, depth: usize) -> Result<(), FsafeError> {
    for name in tree::entries(root)? {
        let info = root.stat_at(&name)?.info;
        let fd = opened(root, &name, info)?;
        if info.kind == FileKind::Directory {
            let next = tree::child_depth(depth)?;
            sync_dir_tree(&Root::from_fd(fd, root.hooks.clone())?, mode, next)?;
        } else {
            sys_unix::sync_fd(&fd, mode, &name)?;
        }
    }
    root.sync_dir(mode)
}
fn reject_source_ancestor(source: &Root, destination: &Root) -> Result<(), FsafeError> {
    let mut current = destination.open_dir("")?;
    loop {
        if current.identity() == source.identity() {
            return Err(FsafeError::InvalidPath);
        }
        let parent = Root::from_fd(sys_unix::open_dir(&current.fd, "..")?, None)?;
        if parent.identity() == current.identity() {
            return Ok(());
        }
        current = parent;
    }
}
/// Reopen a destination directory this copy created, refusing a replacement.
fn reopen_destination(top: &Root, rel: &str, identity: Identity) -> Result<Root, FsafeError> {
    let directory = top.open_dir(rel)?;
    if directory.identity() != identity {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(directory)
}
/// Copy `src` into the directory `rel` below `top`, which has the given identity.
///
/// No destination descriptor is held across recursion, so a level costs one descriptor.
fn copy_dir(
    src: &Root,
    top: &Root,
    rel: &str,
    identity: Identity,
    depth: usize,
) -> Result<(), FsafeError> {
    let mut destination = None;
    for name in tree::entries(src)? {
        let info = src.stat_at(&name)?.info;
        let fd = opened(src, &name, info)?;
        let dst = match destination.take() {
            Some(directory) => directory,
            None => reopen_destination(top, rel, identity)?,
        };
        if info.kind == FileKind::Directory {
            let next = tree::child_depth(depth)?;
            dst.mkdir_at(&name, 0o700)?;
            let created = dst.open_dir(&name)?.identity();
            drop(dst);
            let child_rel = if rel.is_empty() {
                name.clone()
            } else {
                format!("{rel}/{name}")
            };
            let child = Root::from_fd(fd, src.hooks.clone())?;
            copy_dir(&child, top, &child_rel, created, next)?;
            let copied = reopen_destination(top, &child_rel, created)?;
            chmod(&copied.fd, info.mode & 0o777, &name)?;
        } else {
            let out = sys_unix::retry(|| {
                fs::openat(
                    &dst.fd,
                    name.as_str(),
                    OFlags::WRONLY
                        | OFlags::CREATE
                        | OFlags::EXCL
                        | OFlags::NOFOLLOW
                        | OFlags::CLOEXEC,
                    Mode::from_raw_mode((info.mode & 0o777) as _),
                )
            })
            .map_err(|e| sys_unix::error("create", &name, e))?;
            let mut input = std::fs::File::from(fd);
            let mut output = std::fs::File::from(out);
            std::io::copy(&mut input, &mut output).map_err(|source| FsafeError::Io {
                op: "copy",
                path: name.clone(),
                source,
            })?;
            chmod(&output, info.mode & 0o777, &name)?;
            destination = Some(dst);
        }
    }
    Ok(())
}
fn seal_dir(root: &Root, depth: usize) -> Result<(), FsafeError> {
    for name in tree::entries(root)? {
        let info = root.stat_at(&name)?.info;
        let fd = opened(root, &name, info)?;
        if info.kind == FileKind::Directory {
            let next = tree::child_depth(depth)?;
            seal_dir(&Root::from_fd(fd, root.hooks.clone())?, next)?;
        } else {
            chmod(
                &fd,
                if info.mode & 0o100 != 0 { 0o500 } else { 0o400 },
                &name,
            )?;
        }
    }
    chmod(&root.fd, 0o500, "")
}
/// Remove `name`, which sits `depth` directory levels below where removal started.
fn remove_entry(parent: &Root, name: &str, depth: usize) -> Result<(), FsafeError> {
    let info = parent.stat_at(name)?.info;
    let fd = opened(parent, name, info)?;
    if info.kind == FileKind::Directory {
        if depth > MAX_DIRECTORY_DEPTH {
            return Err(FsafeError::DepthExceeded);
        }
        chmod(&fd, 0o700, name)?;
        let child = Root::from_fd(fd, parent.hooks.clone())?;
        for n in tree::entries(&child)? {
            remove_entry(&child, &n, depth + 1)?;
        }
    }
    if parent.stat_at(name)?.info.identity != info.identity {
        return Err(FsafeError::IdentityChanged);
    }
    let flags = if info.kind == FileKind::Directory {
        AtFlags::REMOVEDIR
    } else {
        AtFlags::empty()
    };
    sys_unix::retry(|| fs::unlinkat(&parent.fd, name, flags))
        .map_err(|e| sys_unix::error("unlink", name, e))
}
