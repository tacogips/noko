use crate::ErrorKind;
use rustix::fs::{self, FileType, Mode, OFlags};
use std::{
    io::Read,
    os::fd::OwnedFd,
    path::{Component, Path},
};

/// Synchronization points for testing filesystem races. Production callers can use `()`.
pub trait AnydocRaceHooks {
    fn before_root_ancestor_open(&self, _component: &str) {}
    fn before_intermediate_dir_open(&self, _component: &str) {}
    fn before_leaf_open(&self, _rel_path: &str) {}
    fn after_leaf_stat_before_read(&self, _rel_path: &str, _stat_size: u64) {}
}
impl AnydocRaceHooks for () {}

/// A directory pinned by a descriptor for subsequent no-follow reads.
pub struct SafeRootReader {
    fd: OwnedFd,
}

fn dir_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn open_error(error: rustix::io::Errno) -> ErrorKind {
    match error {
        rustix::io::Errno::LOOP | rustix::io::Errno::NOTDIR => ErrorKind::PolicyBlocked,
        _ => ErrorKind::Io,
    }
}

impl SafeRootReader {
    pub fn open_root(path: &Path, hooks: &dyn AnydocRaceHooks) -> Result<Self, ErrorKind> {
        if path.as_os_str().is_empty() {
            return Err(ErrorKind::InvalidArgument);
        }
        let mut fd = fs::open(
            if path.is_absolute() { "/" } else { "." },
            dir_flags(),
            Mode::empty(),
        )
        .map_err(open_error)?;
        for component in path.components() {
            match component {
                Component::RootDir | Component::CurDir => {}
                Component::Normal(component) => {
                    let component = component.to_str().ok_or(ErrorKind::InvalidArgument)?;
                    if component.as_bytes().contains(&0) {
                        return Err(ErrorKind::InvalidArgument);
                    }
                    hooks.before_root_ancestor_open(component);
                    fd = fs::openat(&fd, component, dir_flags(), Mode::empty())
                        .map_err(open_error)?;
                }
                _ => return Err(ErrorKind::PolicyBlocked),
            }
        }
        Ok(Self { fd })
    }

    pub fn read_bounded(
        &self,
        rel: &str,
        max_input_bytes: u64,
        hooks: &dyn AnydocRaceHooks,
    ) -> Result<Vec<u8>, ErrorKind> {
        if max_input_bytes > 256_000_000 {
            return Err(ErrorKind::ResourceLimit);
        }
        let parts = noko_fsafe::split_rel(rel).map_err(|_| ErrorKind::PolicyBlocked)?;
        let (leaf, parents) = parts.split_last().ok_or(ErrorKind::PolicyBlocked)?;
        let mut parent = rustix::io::fcntl_dupfd_cloexec(&self.fd, 0).map_err(|_| ErrorKind::Io)?;
        for component in parents {
            hooks.before_intermediate_dir_open(component);
            parent = fs::openat(&parent, component.as_str(), dir_flags(), Mode::empty())
                .map_err(open_error)?;
        }
        hooks.before_leaf_open(rel);
        let fd = fs::openat(
            &parent,
            leaf.as_str(),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(open_error)?;
        let stat = fs::fstat(&fd).map_err(|_| ErrorKind::Io)?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
            return Err(ErrorKind::PolicyBlocked);
        }
        let size = u64::try_from(stat.st_size).map_err(|_| ErrorKind::Io)?;
        if size > max_input_bytes {
            return Err(ErrorKind::ResourceLimit);
        }
        hooks.after_leaf_stat_before_read(rel, size);
        let mut bytes = Vec::new();
        std::fs::File::from(fd)
            .take(max_input_bytes + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| ErrorKind::Io)?;
        if bytes.len() as u64 > max_input_bytes {
            return Err(ErrorKind::ResourceLimit);
        }
        Ok(bytes)
    }
}
