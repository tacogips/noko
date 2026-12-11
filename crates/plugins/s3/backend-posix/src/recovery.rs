use noko_plugin_s3_core::BackendError;
use rustix::fs::{self, AtFlags, Dir, Mode, OFlags};
use std::{
    collections::HashSet,
    io::Read,
    os::fd::{AsFd, OwnedFd},
};

pub(crate) const STAGE_PREFIX: &str = ".s3-gateway-";
pub(crate) const RECORD_SUFFIX: &str = ".commit";

/// Recovery of pending commits, performed while no writes are active.
pub struct RecoverPendingCommits {
    cap: usize,
}
impl Default for RecoverPendingCommits {
    fn default() -> Self {
        Self { cap: 10_000 }
    }
}
impl RecoverPendingCommits {
    pub fn new(cap: usize) -> Self {
        Self { cap }
    }
    /// Roll back unpublished staging files and sync published records before cleanup.
    pub fn recover(&self, parent: impl AsFd) -> Result<usize, BackendError> {
        let mut dir = Dir::read_from(&parent).map_err(|_| BackendError::Internal)?;
        let mut names = Vec::new();
        while let Some(entry) = dir.read() {
            let entry = entry.map_err(|_| BackendError::Internal)?;
            let name = entry
                .file_name()
                .to_str()
                .map_err(|_| BackendError::InvalidObjectKey)?;
            if name.starts_with(STAGE_PREFIX)
                && (name.ends_with(".tmp") || name.ends_with(RECORD_SUFFIX))
            {
                names.push(name.to_owned());
            }
        }
        let pending: HashSet<_> = names
            .iter()
            .map(|name| {
                name.trim_end_matches(RECORD_SUFFIX)
                    .trim_end_matches(".tmp")
            })
            .collect();
        if pending.len() > self.cap {
            return Err(BackendError::EntityTooLarge);
        }
        let mut handled = HashSet::new();
        let mut count = 0;
        for record in names.iter().filter(|name| name.ends_with(RECORD_SUFFIX)) {
            let stage = format!("{}.tmp", record.trim_end_matches(RECORD_SUFFIX));
            let fd = fs::openat(
                &parent,
                record.as_str(),
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| BackendError::AccessDenied)?;
            let stat = fs::fstat(&fd).map_err(|_| BackendError::Internal)?;
            if fs::FileType::from_raw_mode(stat.st_mode) != fs::FileType::RegularFile
                || stat.st_size > 2048
            {
                return Err(BackendError::AccessDenied);
            }
            let mut leaf = String::new();
            std::fs::File::from(fd)
                .take(2049)
                .read_to_string(&mut leaf)
                .map_err(|_| BackendError::Internal)?;
            if !noko_fsafe::valid_rel(&leaf) || leaf.contains('/') {
                return Err(BackendError::InvalidObjectKey);
            }
            match fs::unlinkat(&parent, stage.as_str(), AtFlags::empty()) {
                Ok(()) => (),
                Err(rustix::io::Errno::NOENT) => (),
                Err(_) => return Err(BackendError::AccessDenied),
            }
            // The destination may already be linked even when the staged name
            // was still present. Persist publication before removing its record.
            fs::fsync(&parent).map_err(|_| BackendError::Internal)?;
            fs::unlinkat(&parent, record.as_str(), AtFlags::empty())
                .map_err(|_| BackendError::Internal)?;
            handled.insert(stage);
            count += 1;
        }
        for stage in names
            .iter()
            .filter(|name| name.ends_with(".tmp") && !handled.contains(*name))
        {
            fs::unlinkat(&parent, stage.as_str(), AtFlags::empty())
                .map_err(|_| BackendError::Internal)?;
            count += 1;
        }
        Ok(count)
    }
}

// A 1024-byte key has at most 511 parent segments, plus a bucket and,
// for managed layouts, the .s3-gateway-objects directory. Allow a small margin.
const MAX_RECOVERY_DEPTH: usize = 520;
const MAX_RECOVERY_DIRECTORIES: usize = 10_000_000;
const RECOVERY_DESCRIPTOR_WINDOW: usize = 64;

pub(crate) fn recover_tree(root: impl AsFd) -> Result<(), BackendError> {
    recover_tree_with_limit(root, MAX_RECOVERY_DIRECTORIES)
}

fn recover_tree_with_limit(root: impl AsFd, directory_limit: usize) -> Result<(), BackendError> {
    recover_tree_with_opener(root, directory_limit, |parent, name| {
        crate::layout::open_dir(parent, name)
    })
}

struct RecoveryFrame {
    name: String,
    fd: Option<OwnedFd>,
    children: Vec<String>,
}

fn recovery_frame(
    name: String,
    fd: OwnedFd,
    remaining: &mut usize,
) -> Result<RecoveryFrame, BackendError> {
    let count = RecoverPendingCommits::new(*remaining).recover(&fd)?;
    *remaining -= count;
    let mut dir = Dir::read_from(&fd).map_err(|_| BackendError::Internal)?;
    let mut children = Vec::new();
    while let Some(entry) = dir.read() {
        let entry = entry.map_err(|_| BackendError::Internal)?;
        let name = entry
            .file_name()
            .to_str()
            .map_err(|_| BackendError::InvalidObjectKey)?;
        if name == "." || name == ".." || name.starts_with(STAGE_PREFIX) {
            continue;
        }
        let stat =
            fs::statat(&fd, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| BackendError::Internal)?;
        match fs::FileType::from_raw_mode(stat.st_mode) {
            fs::FileType::Directory => children.push(name.to_owned()),
            fs::FileType::RegularFile => (),
            _ => return Err(BackendError::AccessDenied),
        }
    }
    Ok(RecoveryFrame {
        name,
        fd: Some(fd),
        children,
    })
}

fn recover_tree_with_opener(
    root: impl AsFd,
    directory_limit: usize,
    mut open_child: impl FnMut(&OwnedFd, &str) -> Result<OwnedFd, BackendError>,
) -> Result<(), BackendError> {
    let root = crate::layout::open_dir(root, ".")?;
    let mut remaining = 10_000;
    let root_fd = crate::layout::open_dir(&root, ".")?;
    let mut stack = vec![recovery_frame(String::new(), root_fd, &mut remaining)?];
    let mut directories = 1usize;
    while !stack.is_empty() {
        let last = stack.len() - 1;
        let Some(name) = stack[last].children.pop() else {
            stack.pop();
            continue;
        };
        if last >= MAX_RECOVERY_DEPTH || directories >= directory_limit {
            return Err(BackendError::RecoveryLimitExceeded);
        }
        // Evicted ancestors need reopening only when they have unexplored siblings.
        if stack[last].fd.is_none() {
            let held = (0..last).rev().find(|&i| stack[i].fd.is_some());
            let start = held.map_or(0, |i| i + 1);
            if held.is_none() {
                stack[0].fd = Some(crate::layout::open_dir(&root, ".")?);
            }
            for i in start.max(1)..=last {
                let fd = open_child(
                    stack[i - 1].fd.as_ref().ok_or(BackendError::Internal)?,
                    &stack[i].name,
                )?;
                stack[i].fd = Some(fd);
                if i >= RECOVERY_DESCRIPTOR_WINDOW {
                    stack[i - RECOVERY_DESCRIPTOR_WINDOW].fd = None;
                }
            }
        }
        let fd = open_child(
            stack[last].fd.as_ref().ok_or(BackendError::Internal)?,
            &name,
        )?;
        directories += 1;
        if stack.len() >= RECOVERY_DESCRIPTOR_WINDOW {
            stack[last + 1 - RECOVERY_DESCRIPTOR_WINDOW].fd = None;
        }
        stack.push(recovery_frame(name, fd, &mut remaining)?);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn directory_limit_accepts_boundary_and_rejects_excess() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["a", "b", "c"] {
            std::fs::create_dir(dir.path().join(name)).unwrap();
        }
        let root = fs::open(
            dir.path(),
            OFlags::RDONLY | OFlags::DIRECTORY,
            Mode::empty(),
        )
        .unwrap();
        assert!(recover_tree_with_limit(&root, 4).is_ok());
        assert_eq!(
            recover_tree_with_limit(&root, 3),
            Err(BackendError::RecoveryLimitExceeded)
        );
    }

    #[test]
    fn recovery_opens_each_directory_once() {
        let dir = tempfile::tempdir().unwrap();
        for path in ["a/b/c", "a/b/d", "a/e", "f/g"] {
            std::fs::create_dir_all(dir.path().join(path)).unwrap();
        }
        let root = fs::open(
            dir.path(),
            OFlags::RDONLY | OFlags::DIRECTORY,
            Mode::empty(),
        )
        .unwrap();
        let mut opens = 0;
        recover_tree_with_opener(&root, 8, |parent, name| {
            opens += 1;
            crate::layout::open_dir(parent, name)
        })
        .unwrap();
        assert_eq!(opens, 7);
    }
    #[test]
    fn deep_chain_opens_linearly() {
        let dir = tempfile::tempdir().unwrap();
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC;
        let root = fs::open(dir.path(), flags, Mode::empty()).unwrap();
        let mut fd = crate::layout::open_dir(&root, ".").unwrap();
        for _ in 0..511 {
            fs::mkdirat(&fd, "d", Mode::from_raw_mode(0o700)).unwrap();
            fd = crate::layout::open_dir(&fd, "d").unwrap();
        }
        drop(fd);
        let mut opens = 0;
        recover_tree_with_opener(&root, 512, |parent, name| {
            opens += 1;
            crate::layout::open_dir(parent, name)
        })
        .unwrap();
        assert!(opens < 2 * 511, "{opens} opens for 511 directories");
        // Avoid path-length limits during temporary directory cleanup.
        for _ in 1..511 {
            let child = crate::layout::open_dir(&root, "d").unwrap();
            fs::renameat(&child, "d", &root, "next").unwrap();
            fs::unlinkat(&root, "d", AtFlags::REMOVEDIR).unwrap();
            fs::renameat(&root, "next", &root, "d").unwrap();
        }
        fs::unlinkat(&root, "d", AtFlags::REMOVEDIR).unwrap();
    }
}
