use noko_plugin_s3_core::BackendError;
use rustix::fs::{self, AtFlags, Dir, Mode, OFlags};
use std::{collections::HashSet, io::Read, os::fd::AsFd};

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
                Err(rustix::io::Errno::NOENT) => {
                    fs::fsync(&parent).map_err(|_| BackendError::Internal)?;
                }
                Err(_) => return Err(BackendError::AccessDenied),
            }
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

pub(crate) fn recover_tree(root: impl AsFd) -> Result<(), BackendError> {
    fn walk(fd: impl AsFd, remaining: &mut usize) -> Result<(), BackendError> {
        let count = RecoverPendingCommits::new(*remaining).recover(&fd)?;
        *remaining -= count;
        let mut dir = Dir::read_from(&fd).map_err(|_| BackendError::Internal)?;
        while let Some(entry) = dir.read() {
            let entry = entry.map_err(|_| BackendError::Internal)?;
            let name = entry
                .file_name()
                .to_str()
                .map_err(|_| BackendError::InvalidObjectKey)?;
            if name == "." || name == ".." || name.starts_with(STAGE_PREFIX) {
                continue;
            }
            let stat = fs::statat(&fd, name, AtFlags::SYMLINK_NOFOLLOW)
                .map_err(|_| BackendError::Internal)?;
            match fs::FileType::from_raw_mode(stat.st_mode) {
                fs::FileType::Directory => walk(crate::layout::open_dir(&fd, name)?, remaining)?,
                fs::FileType::RegularFile => (),
                _ => return Err(BackendError::AccessDenied),
            }
        }
        Ok(())
    }
    walk(root, &mut 10_000)
}
