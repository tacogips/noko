//! Lifetime of a sealed detached execution tree.
use noko_dirtxn::pinfs::Detached;
use noko_fsafe::{FsafeError, Root};
use std::fmt;

/// Owns a sealed, detached registry tree until the last execution handle drops.
pub struct PinnedExecutionRoot {
    detached: Option<Detached>,
}
impl fmt::Debug for PinnedExecutionRoot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PinnedExecutionRoot")
            .finish_non_exhaustive()
    }
}
impl PinnedExecutionRoot {
    pub(crate) fn new(detached: Detached) -> Self {
        Self {
            detached: Some(detached),
        }
    }
    /// Open a directory within the sealed snapshot without reopening a configured path.
    pub fn open_dir(&self, relative: &str) -> Result<Root, FsafeError> {
        self.root().open_dir("capture")?.open_dir(relative)
    }
    pub(crate) fn root(&self) -> &Root {
        self.detached.as_ref().expect("live pinned root").root()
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
