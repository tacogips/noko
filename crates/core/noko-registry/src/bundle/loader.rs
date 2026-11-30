//! Contained reads for authored workflow bundles.
use std::{
    collections::BTreeMap,
    path::{Component, Path},
};

use noko_fsafe::{FsafeError, Root};
use noko_workflow::model::AuthoredWorkflow;

/// A complete in-memory view of authored files. Missing entries do not fall back to disk.
#[derive(Debug, Clone, Default)]
pub struct AuthoredOverlay {
    files: BTreeMap<String, Vec<u8>>,
}

impl AuthoredOverlay {
    /// Construct an overlay, rejecting unsafe bundle-relative paths.
    pub fn new(files: BTreeMap<String, Vec<u8>>) -> Result<Self, LoadError> {
        if files.keys().any(|path| !valid_path(path)) {
            return Err(LoadError::InvalidPath);
        }
        Ok(Self { files })
    }
}

/// Bundle loading failure.
#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error("invalid bundle-relative path")]
    InvalidPath,
    #[error("overlay file missing")]
    MissingOverlayFile,
    #[error("bundle file exceeds its size limit")]
    TooLarge,
    #[error("bundle filesystem error: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("invalid workflow document: {0}")]
    Workflow(#[from] serde_json::Error),
}

fn valid_path(path: &str) -> bool {
    !path.is_empty()
        && Path::new(path)
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
}

/// Reader anchored to a no-follow directory or a complete authored overlay.
pub enum BundleReader {
    /// Disk reads use the pinned directory and never follow symlinks.
    Disk(Root),
    /// Read only supplied files, with no disk fallback.
    Overlay(AuthoredOverlay),
}

impl BundleReader {
    /// Open a bundle directory without following symlinks in its path.
    pub fn open(path: &Path) -> Result<Self, LoadError> {
        Ok(Self::Disk(Root::open(path, true, None)?))
    }

    /// Read a contained regular file, applying a caller-supplied size limit.
    pub fn read(&self, path: &str, max_bytes: u64) -> Result<Vec<u8>, LoadError> {
        if !valid_path(path) {
            return Err(LoadError::InvalidPath);
        }
        match self {
            Self::Disk(root) => Ok(root.read_file(path, max_bytes)?),
            Self::Overlay(overlay) => {
                let bytes = overlay
                    .files
                    .get(path)
                    .ok_or(LoadError::MissingOverlayFile)?;
                if u64::try_from(bytes.len()).map_err(|_| LoadError::TooLarge)? > max_bytes {
                    return Err(LoadError::TooLarge);
                }
                Ok(bytes.clone())
            }
        }
    }

    pub(crate) fn overlay_paths(&self) -> Option<Vec<String>> {
        match self {
            Self::Disk(_) => None,
            Self::Overlay(overlay) => Some(overlay.files.keys().cloned().collect()),
        }
    }

    /// Decode the authored workflow document from the same reader as bundle assets.
    pub fn workflow(&self, max_bytes: u64) -> Result<AuthoredWorkflow, LoadError> {
        Ok(serde_json::from_slice(
            &self.read("workflow.json", max_bytes)?,
        )?)
    }
}
