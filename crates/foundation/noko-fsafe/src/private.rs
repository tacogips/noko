use crate::{FileKind, FsafeError, OwnerCheck, Root, check_owner_policy, sys_unix};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::{
    io::Read,
    path::{Component, Path, PathBuf},
};

/// Paths of root-owned symbolic links explicitly permitted during directory creation.
#[derive(Debug, Clone, Default)]
pub struct PrivateDirOptions {
    pub allow_root_owned_symlinks: Vec<PathBuf>,
}

impl PrivateDirOptions {
    /// Permit the platform's trusted system directory links.
    #[must_use]
    pub fn platform_defaults() -> Self {
        system_links()
    }
}

/// Ensure the final directory exists and is owned by the current user with mode 0700.
fn walk_private(path: &Path, opts: &PrivateDirOptions, create: bool) -> Result<Root, FsafeError> {
    if path.as_os_str().is_empty() {
        return Err(FsafeError::InvalidPath);
    }
    let start = if path.is_absolute() {
        Path::new("/")
    } else {
        Path::new(".")
    };
    let mut root = Root::open(start, false, None)?;
    let mut current = start.to_path_buf();
    for component in path.components() {
        let name = match component {
            Component::RootDir | Component::CurDir => continue,
            Component::Normal(n) => n.to_str().ok_or(FsafeError::InvalidPath)?,
            _ => return Err(FsafeError::InvalidPath),
        };
        current.push(name);
        let stat = match sys_unix::retry(|| fs::statat(&root.fd, name, AtFlags::SYMLINK_NOFOLLOW)) {
            Ok(s) => s,
            Err(rustix::io::Errno::NOENT) if create => {
                match sys_unix::retry(|| fs::mkdirat(&root.fd, name, Mode::from_raw_mode(0o700))) {
                    Ok(()) | Err(rustix::io::Errno::EXIST) => {}
                    Err(e) => return Err(sys_unix::error("mkdir", name, e)),
                }
                sys_unix::retry(|| fs::statat(&root.fd, name, AtFlags::SYMLINK_NOFOLLOW))
                    .map_err(|e| sys_unix::error("stat", name, e))?
            }
            Err(e) => return Err(sys_unix::error("stat", name, e)),
        };
        root = if FileType::from_raw_mode(stat.st_mode) == FileType::Symlink {
            if stat.st_uid != 0 || !opts.allow_root_owned_symlinks.iter().any(|p| p == &current) {
                return Err(FsafeError::Symlink);
            }
            let parent_info = sys_unix::info(&root.fd)?;
            if parent_info.uid != 0 || parent_info.mode & 0o022 != 0 {
                return Err(FsafeError::Symlink);
            }
            let fd = sys_unix::retry(|| {
                fs::openat(
                    &root.fd,
                    name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            })
            .map_err(|e| sys_unix::error("open directory", name, e))?;
            Root::from_fd(fd, None)?
        } else {
            root.open_dir(name)?
        };
    }
    Ok(root)
}

/// Ensure the final directory exists and is owned by the current user with mode 0700.
pub fn ensure_private_dir(path: &Path, opts: &PrivateDirOptions) -> Result<(), FsafeError> {
    let root = walk_private(path, opts, true)?;
    check_owner_policy(
        &sys_unix::info(&root.fd)?,
        &OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        rustix::process::geteuid().as_raw(),
    )
}
/// Atomically write a private file under its pinned parent.
pub fn write_private(path: &Path, data: &[u8]) -> Result<(), FsafeError> {
    let parent = path.parent().ok_or(FsafeError::InvalidPath)?;
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let leaf = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or(FsafeError::InvalidPath)?;
    walk_private(parent, &system_links(), false)?.write_atomic(leaf, data, 0o600)
}
/// Read a regular private file after checking owner, mode, link count and size.
pub fn read_private(
    path: &Path,
    max_bytes: u64,
    check: &OwnerCheck,
) -> Result<Vec<u8>, FsafeError> {
    let parent = path.parent().ok_or(FsafeError::InvalidPath)?;
    let parent = if parent.as_os_str().is_empty() {
        Path::new(".")
    } else {
        parent
    };
    let leaf = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or(FsafeError::InvalidPath)?;
    let root = walk_private(parent, &system_links(), false)?;
    let fd = sys_unix::retry(|| {
        fs::openat(
            &root.fd,
            leaf,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
    })
    .map_err(|e| sys_unix::error("open private", leaf, e))?;
    let info = sys_unix::info(&fd)?;
    check_owner_policy(&info, check, rustix::process::geteuid().as_raw())?;
    if info.kind != FileKind::Regular {
        return Err(FsafeError::NotRegular);
    }
    if info.size > max_bytes {
        return Err(FsafeError::TooLarge);
    }
    let mut bytes = Vec::new();
    std::fs::File::from(fd)
        .take(max_bytes.saturating_add(1))
        .read_to_end(&mut bytes)
        .map_err(|source| FsafeError::Io {
            op: "read private",
            path: path.display().to_string(),
            source,
        })?;
    if bytes.len() as u64 > max_bytes {
        return Err(FsafeError::TooLarge);
    }
    Ok(bytes)
}

fn system_links() -> PrivateDirOptions {
    #[cfg(target_os = "macos")]
    {
        PrivateDirOptions {
            allow_root_owned_symlinks: vec![PathBuf::from("/var"), PathBuf::from("/tmp")],
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        PrivateDirOptions::default()
    }
}
