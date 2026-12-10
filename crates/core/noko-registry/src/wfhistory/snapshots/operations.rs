//! Verified history listing and exclusive restoration.
use super::*;
use crate::wfhistory::identity::BundleIdentity;

impl SnapshotStore {
    /// List verified snapshots in descending creation-time and identifier order.
    pub fn list_bundles(
        &self,
        owner: &BundleIdentity,
        limit: usize,
        before: Option<&str>,
    ) -> Result<Vec<BundleSnapshotManifest>, SnapshotError> {
        self.require_roots()?;
        if !(1..=1000).contains(&limit) || before.is_some_and(|id| !is_safe_snapshot_cursor(id)) {
            return Err(SnapshotError::InvalidPaging);
        }
        let snapshots = match self.root.open_dir("snapshots") {
            Ok(root) => root,
            Err(FsafeError::Io { ref source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return if before.is_some() {
                    Err(SnapshotError::NotFound)
                } else {
                    Ok(Vec::new())
                };
            }
            Err(error) => return Err(error.into()),
        };
        let mut manifests = Vec::new();
        for id in snapshots.names_at("")? {
            if id.starts_with('.') {
                continue;
            }
            if !safe_name(&id) {
                return Err(SnapshotError::Integrity);
            }
            manifests.push(self.read_bundle(&id, owner)?.0);
        }
        manifests.sort_by(|a, b| {
            b.created_at
                .cmp(&a.created_at)
                .then_with(|| b.snapshot_id.cmp(&a.snapshot_id))
        });
        let start = match before {
            Some(id) => {
                manifests
                    .iter()
                    .position(|m| m.snapshot_id == id)
                    .ok_or(SnapshotError::NotFound)?
                    + 1
            }
            None => 0,
        };
        self.require_roots()?;
        Ok(manifests.into_iter().skip(start).take(limit).collect())
    }

    /// Restore verified owned files as a new directory under a private parent.
    pub fn restore_bundle(
        &self,
        id: &str,
        owner: &BundleIdentity,
        destination: &Path,
    ) -> Result<(), SnapshotError> {
        let (_, files) = self.read_bundle(id, owner)?;
        if !absolute_normal(destination) {
            return Err(SnapshotError::Integrity);
        }
        let parent_path = destination.parent().ok_or(SnapshotError::Integrity)?;
        let name = destination
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(SnapshotError::Integrity)?;
        if !safe_name(name) {
            return Err(SnapshotError::Integrity);
        }
        let parent = Root::open(parent_path, true, None)?;
        verify_private_parent(&parent)?;
        let temp = format!(".restore-{}", uuid::Uuid::new_v4());
        parent.mkdir_at(&temp, 0o700)?;
        let result = (|| {
            let stage = parent.open_dir(&temp)?;
            for file in files {
                let path = &file.metadata.relative_path;
                if path.starts_with(".noko-shared-nodes/")
                    || path.starts_with(".riela-shared-nodes/")
                {
                    continue;
                }
                let parts: Vec<_> = path.split('/').collect();
                if parts
                    .iter()
                    .any(|p| p.is_empty() || *p == "." || *p == ".." || p.contains('\\'))
                {
                    return Err(SnapshotError::Integrity);
                }
                let mut current = stage.open_dir("")?;
                for component in &parts[..parts.len() - 1] {
                    current = directory(&current, component, 0o755)?;
                }
                current.write_atomic(
                    parts[parts.len() - 1],
                    &file.bytes,
                    if file.metadata.executable {
                        0o755
                    } else {
                        0o644
                    },
                )?;
            }
            stage.sync_tree("", SyncMode::StandardFsync)?;
            check_path(parent_path, &parent)?;
            self.require_roots()?;
            parent.rename_exclusive(&temp, name)?;
            Ok(())
        })();
        if result.is_err() {
            parent.remove_sealed_tree(&temp)?;
        }
        result
    }
}
