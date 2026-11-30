//! Selection of the pinned history store for a workflow.
use std::path::{Component, Path};

use noko_fsafe::{FsafeError, Root};

use super::{
    identity::{BundleIdentity, HistoryScope},
    snapshots::{SnapshotError, SnapshotStore},
};

fn valid_relative(path: &str) -> bool {
    !path.is_empty()
        && !path.contains('\\')
        && path
            .split('/')
            .all(|part| !part.is_empty() && part != "." && part != "..")
        && Path::new(path)
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
}

/// Opens the existing selected history directory under the pinned scope.
/// `home` is the user's home directory, independently of any workflow-home override.
/// A recorded root takes precedence over a configured root. When neither exists,
/// the legacy default is selected only if the current default is absent.
pub fn open_history_root(
    target: &BundleIdentity,
    working_directory: &Path,
    home: &Path,
    recorded_root: Option<&str>,
    configured_root: Option<&str>,
) -> Result<SnapshotStore, SnapshotError> {
    let id = &target.workflow_id;
    if id.is_empty()
        || id.len() > 128
        || !id.as_bytes()[0].is_ascii_alphanumeric()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(SnapshotError::Integrity);
    }
    let scope = match target.source_scope {
        HistoryScope::User => home,
        HistoryScope::Project | HistoryScope::Direct => working_directory,
    };
    let selected = if let Some(path) = recorded_root.or(configured_root) {
        if !valid_relative(path) {
            return Err(SnapshotError::Integrity);
        }
        path
    } else {
        let pinned = Root::open(scope, true, None)?;
        match pinned.open_dir(".noko/workflow-history") {
            Ok(_) => ".noko/workflow-history",
            Err(FsafeError::Io { ref source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                match pinned.open_dir(".riela/workflow-history") {
                    Ok(_) => ".riela/workflow-history",
                    Err(FsafeError::Io { ref source, .. })
                        if source.kind() == std::io::ErrorKind::NotFound =>
                    {
                        ".noko/workflow-history"
                    }
                    Err(error) => return Err(error.into()),
                }
            }
            Err(error) => return Err(error.into()),
        }
    };
    SnapshotStore::open(
        scope,
        &scope.join(selected).join(id),
        Path::new(&target.ownership_root),
    )
}
