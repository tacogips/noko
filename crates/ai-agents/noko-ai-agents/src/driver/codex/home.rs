//! Descriptor checks used by isolated Codex home provisioning.

use std::{os::fd::AsFd, path::PathBuf};

use rustix::fs::{self, FileType};

use crate::{
    core::{AuthCoordinationPolicy, CodexError},
    executor::AclProbe,
};

/// Whether an absent shared authentication file is an error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthMode {
    Required,
    Optional,
}

/// Fingerprint and destination identity captured when staging credentials.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthBaseline {
    pub user_home_path: PathBuf,
    pub staged_user_home_identity: (u64, u64),
    pub baseline_digest: [u8; 32],
}

/// Isolated home metadata needed to coordinate cleanup.
#[derive(Debug)]
pub struct IsolatedHome {
    pub private_dir: PathBuf,
    pub linked_entries: Vec<String>,
    pub baseline: Option<AuthBaseline>,
    pub coordination: AuthCoordinationPolicy,
}

fn refused() -> CodexError {
    CodexError::InvalidParams("untrusted authentication storage".into())
}

/// Check a pinned staging parent before creating an entry under it.
pub fn validate_staging_parent(fd: impl AsFd, probe: &dyn AclProbe) -> Result<(), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o022 != 0
        || !matches!(probe.staging_parent_acl_safe(fd.as_fd()), Ok(true))
    {
        return Err(refused());
    }
    Ok(())
}

/// Validate a pinned credential directory and return its device and inode.
pub fn validate_private_directory(
    fd: impl AsFd,
    probe: &dyn AclProbe,
) -> Result<(u64, u64), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o077 != 0
        || !matches!(probe.has_extended_acl(fd.as_fd()), Ok(false))
    {
        return Err(refused());
    }
    Ok((stat.st_dev as u64, stat.st_ino))
}

/// Validate a pinned authentication file before any secret bytes are read.
pub fn validate_auth_file(
    fd: impl AsFd,
    probe: &dyn AclProbe,
    single_link: bool,
) -> Result<(), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o077 != 0
        || stat.st_size < 0
        || stat.st_size as u64 > 1_048_576
        || (single_link && stat.st_nlink != 1)
        || !matches!(probe.has_extended_acl(fd.as_fd()), Ok(false))
    {
        return Err(refused());
    }
    Ok(())
}
