use std::{
    os::fd::OwnedFd,
    path::{Path, PathBuf},
};

use noko_fsafe::{Identity, Root};
use noko_graphql::configuration::ConfigurationError;
use rustix::{
    fs::{self, Mode, OFlags},
    io::Errno,
};

use super::{GrantedRoot, STORAGE_CHILDREN, verify_owner};

/// Identities to recheck before publishing the configuration generation.
/// Empty directories created during preparation remain available for retry.
pub(in crate::configuration) struct ProvisionedDirectories {
    admitted: Vec<(PathBuf, Identity)>,
}

impl ProvisionedDirectories {
    pub(super) fn new(grant: &GrantedRoot, relative: &Path) -> Result<Self, ConfigurationError> {
        let mut pending = Self {
            admitted: Vec::new(),
        };
        let mut path = grant.path.clone();
        let pinned = grant.open()?;
        let mut fd = fs::open(&path, dir_flags(), Mode::empty()).map_err(io)?;
        let opened = fs::fstat(&fd).map_err(io)?;
        if identity(&opened) != pinned.identity() {
            return Err(ConfigurationError::IoFailure);
        }
        pending.admitted.push((path.clone(), grant.identity));
        for component in relative.components() {
            let name = component
                .as_os_str()
                .to_str()
                .ok_or(ConfigurationError::Invalid)?;
            fd = pending.ensure(&fd, &path, name)?;
            path.push(name);
        }
        for child in STORAGE_CHILDREN {
            pending.ensure(&fd, &path, child)?;
        }
        pending.verify()?;
        Ok(pending)
    }

    fn ensure(
        &mut self,
        parent: &OwnedFd,
        parent_path: &Path,
        name: &str,
    ) -> Result<OwnedFd, ConfigurationError> {
        let parent_id = identity(&fs::fstat(parent).map_err(io)?);
        verify_named(parent_path, parent_id)?;
        let path = parent_path.join(name);
        let child = match fs::openat(parent, name, dir_flags(), Mode::empty()) {
            Ok(child) => child,
            Err(Errno::NOENT) => {
                fs::mkdirat(parent, name, Mode::from_raw_mode(0o700)).map_err(io)?;
                fs::openat(parent, name, dir_flags(), Mode::empty()).map_err(io)?
            }
            Err(_) => return Err(ConfigurationError::Invalid),
        };
        let child_id = identity(&fs::fstat(&child).map_err(io)?);
        verify_named(&path, child_id)?;
        // Include existing entries so a retry also syncs any directories left by
        // a prior unsuccessful preparation.
        fs::fsync(parent).map_err(io)?;
        self.admitted.push((path, child_id));
        Ok(child)
    }

    pub(in crate::configuration) fn verify(&self) -> Result<(), ConfigurationError> {
        for (path, expected) in &self.admitted {
            verify_named(path, *expected)?;
        }
        Ok(())
    }
}

fn dir_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn verify_named(path: &Path, expected: Identity) -> Result<(), ConfigurationError> {
    let current = Root::open(path, true, None).map_err(|_| ConfigurationError::IoFailure)?;
    if current.identity() != expected {
        return Err(ConfigurationError::IoFailure);
    }
    verify_owner(&current)
}

// Rustix uses different field widths on supported Unix targets.
#[allow(clippy::unnecessary_cast)]
fn identity(stat: &fs::Stat) -> Identity {
    Identity {
        dev: stat.st_dev as u64,
        ino: stat.st_ino as u64,
    }
}

fn io(_: Errno) -> ConfigurationError {
    ConfigurationError::IoFailure
}
