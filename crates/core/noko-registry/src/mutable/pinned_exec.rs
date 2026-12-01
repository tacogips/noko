//! Lifetime of a sealed detached execution tree.
use noko_dirtxn::pinfs::Detached;
use noko_fsafe::{FsafeError, Root};
use std::{fmt, path::Path, sync::Arc};

/// Owns a sealed, detached registry tree until the last execution handle drops.
pub struct PinnedExecutionRoot {
    detached: Option<Detached>,
    retained: Vec<Arc<PinnedExecutionRoot>>,
}
impl fmt::Debug for PinnedExecutionRoot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PinnedExecutionRoot")
            .field("retained_count", &self.retained.len())
            .finish_non_exhaustive()
    }
}
impl PinnedExecutionRoot {
    pub(crate) fn new(detached: Detached) -> Self {
        Self {
            detached: Some(detached),
            retained: Vec::new(),
        }
    }
    /// Capture verified input while its caller retains the verification guard.
    pub(crate) fn capture_verified(
        source: &Root,
        temporary: &Path,
    ) -> Result<Arc<Self>, super::MutableError> {
        let detached = Detached::create(temporary)?;
        let capture = Self::new(detached);
        source.copy_tree("", capture.root(), "capture")?;
        let copied = capture.root().open_dir("capture")?;
        let digest = super::store::tree_digest(&copied)?;
        if digest != super::store::tree_digest(source)? {
            return Err(super::MutableError::RevisionChangedBeforeLaunch);
        }
        capture.root().seal_execution_readonly("capture")?;
        Ok(Arc::new(capture))
    }
    pub(crate) fn retain_all(retained: Vec<Arc<Self>>) -> Option<Arc<Self>> {
        let mut retained = retained;
        if retained.is_empty() {
            return None;
        }
        let mut primary = retained.remove(0);
        if let Some(root) = Arc::get_mut(&mut primary) {
            root.retained = retained;
            Some(primary)
        } else {
            retained.insert(0, primary);
            Some(Arc::new(Self {
                detached: None,
                retained,
            }))
        }
    }
    pub(crate) fn capture_root(&self) -> Result<Root, FsafeError> {
        self.root().open_dir("capture")
    }
    /// Open a directory within the sealed snapshot without reopening a configured path.
    pub fn open_dir(&self, relative: &str) -> Result<Root, FsafeError> {
        self.root().open_dir("capture")?.open_dir(relative)
    }
    pub(crate) fn root(&self) -> &Root {
        match &self.detached {
            Some(detached) => detached.root(),
            None => self
                .retained
                .first()
                .expect("retention group has a primary root")
                .root(),
        }
    }
}
impl Drop for PinnedExecutionRoot {
    fn drop(&mut self) {
        let Some(detached) = self.detached.take() else {
            return;
        };
        let safe = detached.root().names_at("").is_ok_and(|names| {
            !names.iter().any(|name| {
                matches!(
                    name.as_str(),
                    "active.json"
                        | "active.json.sha256"
                        | ".noko-transaction"
                        | ".riela-transaction"
                )
            })
        });
        if safe && detached.root().remove_sealed_tree("capture").is_ok() {
            let _ = detached.close();
        }
    }
}
