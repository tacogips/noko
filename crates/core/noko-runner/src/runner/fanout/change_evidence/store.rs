//! The durable evidence directory.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use noko_fsafe::{FsafeError, Root};
use serde_json::{Value, json};

use super::snapshot::{ErrorClass, Scanner, classify};
use super::{FailureCode, Selection, SnapshotFailure};

const EVIDENCE_PARENT: &str = "tmp/noko-fanout";
pub(super) const RECORD_PREFIX: &str = "record";
pub(super) const FAILURE_PREFIX: &str = "failure";

/// Position of a durable file: branch index, then per-branch capture sequence.
pub(super) fn parse_name(name: &str, prefix: &str) -> Option<(u64, u64)> {
    let (branch, sequence) = name
        .strip_prefix(prefix)?
        .strip_prefix('-')?
        .strip_suffix(".json")?
        .split_once('-')?;
    Some((branch.parse().ok()?, sequence.parse().ok()?))
}

fn provider(reason: &str, error: impl std::fmt::Display) -> SnapshotFailure {
    SnapshotFailure::new(FailureCode::ProviderError, format!("{reason}: {error}"))
}

/// Capture records and rejection diagnostics of one fanout group run.
pub struct EvidenceStore {
    pub(super) root: Root,
    pub(super) directory: Root,
    pub(super) directory_path: PathBuf,
    /// Workspace-relative evidence directory.
    relative: String,
    /// Diagnostics that could not be written to disk.
    pub(super) unpersisted: Mutex<Vec<Value>>,
    #[cfg(test)]
    pub(super) hook: Option<super::snapshot::ObservationHook>,
}

impl std::fmt::Debug for EvidenceStore {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("EvidenceStore")
            .field("directory", &self.directory_path)
            .finish_non_exhaustive()
    }
}

impl EvidenceStore {
    /// Create or reopen `tmp/noko-fanout/<evidence_id>` below the workspace.
    ///
    /// # Errors
    /// Rejects a non-hexadecimal id and symlink ancestry; reports filesystem
    /// failures as `provider_error`.
    pub fn open(workspace_root: &Path, evidence_id: &str) -> Result<Self, SnapshotFailure> {
        Self::open_directory(workspace_root, evidence_id)
            .map_err(|f| f.at(None, "evidence-directory", None))
    }

    fn open_directory(workspace_root: &Path, evidence_id: &str) -> Result<Self, SnapshotFailure> {
        if evidence_id.is_empty()
            || evidence_id.len() > 128
            || !evidence_id.bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(SnapshotFailure::policy(
                "fanout evidence id must be a hexadecimal string",
            ));
        }
        let unavailable = "fanout evidence directory is unavailable";
        let workspace =
            std::fs::canonicalize(workspace_root).map_err(|e| provider(unavailable, e))?;
        let root = Root::open(&workspace, false, None).map_err(|e| provider(unavailable, e))?;
        let relative = format!("{EVIDENCE_PARENT}/{evidence_id}");
        let ends = relative
            .match_indices('/')
            .map(|(index, _)| index)
            .chain([relative.len()]);
        for end in ends {
            let prefix = &relative[..end];
            match root.mkdir_at(prefix, 0o700) {
                Ok(()) | Err(FsafeError::AlreadyExists) => {}
                Err(error) => return Err(directory_error(error, prefix)),
            }
            // Refuses symlinks and non-directories without following them.
            root.open_dir(prefix)
                .map_err(|error| directory_error(error, prefix))?;
        }
        let directory = root
            .open_dir(&relative)
            .map_err(|error| directory_error(error, &relative))?;
        Ok(Self {
            directory_path: workspace.join(&relative),
            root,
            directory,
            relative,
            unpersisted: Mutex::new(Vec::new()),
            #[cfg(test)]
            hook: None,
        })
    }

    pub(super) fn scanner(&self) -> Scanner<'_> {
        Scanner {
            root: &self.root,
            evidence: &self.relative,
            #[cfg(test)]
            hook: self.hook.as_ref(),
        }
    }

    /// Observe a selection and persist it as a new record. `step_label` is
    /// `fanout-dispatch`, `before:<step>` or `after:<step>`.
    ///
    /// # Errors
    /// A rejected observation is also persisted for `reduce` to report.
    pub fn capture(
        &self,
        branch_index: usize,
        branch_id: &str,
        selection: &Selection,
        step_label: &str,
    ) -> Result<PathBuf, SnapshotFailure> {
        let scanner = self.scanner();
        let observed = scanner
            .validate_selection(&selection.paths, &selection.artifact_roots)
            .and_then(|()| scanner.snapshot(&selection.paths))
            .and_then(|(files, bytes)| {
                let artifacts = scanner.artifact_manifests(&selection.artifact_roots)?;
                Ok((files, bytes, artifacts))
            });
        let (files, source_bytes, artifacts) = match observed {
            Ok(observed) => observed,
            Err(failure) => {
                let failure = failure
                    .describe_filesystem("fanout snapshot could not read the tree")
                    .at(Some(branch_id), step_label, None);
                self.persist_failure(branch_index, failure.diagnostic(step_label));
                return Err(failure);
            }
        };
        let summary = json!({
            "sourceEntries": files.len(),
            "sourceBytes": source_bytes,
            "artifactRoots": artifacts.len(),
            "limits": super::reduce::limits(),
        });
        let mut record = json!({
            "branchId": branch_id,
            "stepId": step_label,
            "roots": sorted_unique(&selection.paths),
            "artifactRoots": sorted_unique(&selection.artifact_roots),
            "files": files,
            "artifacts": artifacts,
            "summary": summary,
        });
        self.persist_new(RECORD_PREFIX, branch_index, |path| {
            record["artifactPath"] = path.to_string_lossy().into_owned().into();
            record.sort_all_objects();
            serde_json::to_vec(&record)
        })
        .map_err(|error| {
            provider("fanout evidence record could not be persisted", error).at(
                Some(branch_id),
                step_label,
                None,
            )
        })
    }

    fn persist_failure(&self, branch_index: usize, diagnostic: Value) {
        let written = self.persist_new(FAILURE_PREFIX, branch_index, |_| {
            serde_json::to_vec(&diagnostic)
        });
        if written.is_err() {
            // The caller still receives the rejection; keep it for this process.
            self.unpersisted
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(diagnostic);
        }
    }

    /// Publish a new file under the next free sequence number of its branch,
    /// never replacing an existing one.
    fn persist_new(
        &self,
        prefix: &str,
        branch_index: usize,
        mut encode: impl FnMut(&Path) -> serde_json::Result<Vec<u8>>,
    ) -> Result<PathBuf, Box<dyn std::error::Error + Send + Sync>> {
        let branch = branch_index as u64;
        let mut sequence = self
            .directory
            .names_at("")?
            .iter()
            .filter_map(|name| {
                parse_name(name, RECORD_PREFIX).or_else(|| parse_name(name, FAILURE_PREFIX))
            })
            .filter(|(index, _)| *index == branch)
            .map(|(_, sequence)| sequence.saturating_add(1))
            .max()
            .unwrap_or(0);
        loop {
            let name = format!("{prefix}-{branch:010}-{sequence:010}.json");
            let path = self.directory_path.join(&name);
            let pending = format!(".pending-{}", uuid::Uuid::new_v4());
            self.directory
                .write_atomic(&pending, &encode(&path)?, 0o600)?;
            match self.directory.rename_exclusive(&pending, &name) {
                Ok(()) => return Ok(path),
                Err(error) => {
                    self.directory.remove_file(&pending)?;
                    if !matches!(error, FsafeError::AlreadyExists) {
                        return Err(error.into());
                    }
                    sequence = sequence.checked_add(1).ok_or(error)?;
                }
            }
        }
    }
}

fn sorted_unique(values: &[String]) -> Vec<&String> {
    values
        .iter()
        .collect::<std::collections::BTreeSet<_>>()
        .into_iter()
        .collect()
}

fn directory_error(error: FsafeError, path: &str) -> SnapshotFailure {
    if classify(&error) == ErrorClass::Symlink {
        SnapshotFailure::policy("fanout change tracking refuses symlink ancestry").path(path)
    } else {
        provider("fanout evidence directory is unavailable", error).path(path)
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;

    #[test]
    fn capture_persists_sorted_nested_summary() {
        let workspace = tempfile::tempdir().unwrap();
        std::fs::write(workspace.path().join("input"), b"x").unwrap();
        let store = EvidenceStore::open(workspace.path(), "0123abcd").unwrap();
        let selection = Selection {
            paths: vec!["input".into()],
            artifact_roots: vec![],
        };
        let path = store
            .capture(0, "branch", &selection, "before:work")
            .unwrap();
        let data = std::fs::read_to_string(path).unwrap();
        assert!(data.contains(concat!(
            r#""summary":{"artifactRoots":0,"limits":{"artifactRoots":64,"#,
            r#""artifactScanEntries":200000,"sourceEntries":512,"sourceFileBytes":8000000,"#,
            r#""sourcePaths":512,"sourceTotalBytes":64000000},"sourceBytes":1,"sourceEntries":1}"#,
        )));
    }
}
