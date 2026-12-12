//! Canonical schema-2 multi-file snapshots.
use super::*;
use crate::wfhistory::{
    identity::BundleIdentity,
    inventory::{BundleInventory, FileMetadata, InventoryFile, bundle_digest},
};
use chrono::{DateTime, SecondsFormat, Utc};
use std::collections::{BTreeMap, BTreeSet};

/// Reference-compatible multi-file snapshot metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BundleSnapshotManifest {
    pub schema_version: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub storage_format: Option<String>,
    pub snapshot_id: String,
    pub target: BundleIdentity,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_by_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_before_change_set_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_before_restore_id: Option<String>,
    pub created_at: String,
    pub bundle_digest: String,
    pub files: Vec<FileMetadata>,
    pub retention_class: String,
    pub redaction_status: String,
    pub integrity_algorithm: String,
    pub complete: bool,
}

fn canonical<T: Serialize>(value: &T) -> Result<Vec<u8>, SnapshotError> {
    let mut value = serde_json::to_value(value)?;
    value.sort_all_objects();
    Ok(serde_json::to_vec(&value)?)
}

fn check_manifest(
    m: &BundleSnapshotManifest,
    id: &str,
    owner: &BundleIdentity,
) -> Result<(), SnapshotError> {
    let date = DateTime::parse_from_rfc3339(&m.created_at).map_err(|_| SnapshotError::Integrity)?;
    if !matches!(
        (m.schema_version, m.storage_format.as_deref()),
        (1, None | Some("raw-objects")) | (2, Some("content-addressed-chunks"))
    ) || m.snapshot_id != id
        || !safe_name(id)
        || !m.target.shares_history_owner(owner)
        || date
            .with_timezone(&Utc)
            .to_rfc3339_opts(SecondsFormat::Millis, true)
            != m.created_at
        || m.retention_class != "standard"
        || m.redaction_status != "not-required"
        || m.integrity_algorithm != "sha256"
        || !m.complete
        || bundle_digest(&m.target, &m.files).map_err(|_| SnapshotError::Integrity)?
            != m.bundle_digest
        || [
            &m.created_by_session_id,
            &m.created_before_change_set_id,
            &m.created_before_restore_id,
        ]
        .iter()
        .any(|v| v.as_ref().is_some_and(|s| !safe_name(s)))
    {
        return Err(SnapshotError::Integrity);
    }
    Ok(())
}

fn optional_directory(root: &Root, name: &str) -> Result<Option<Root>, SnapshotError> {
    match root.open_dir(name) {
        Ok(directory) => Ok(Some(directory)),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(None)
        }
        Err(error) => Err(error.into()),
    }
}

pub(crate) fn verify_storage_parent(root: &Root) -> Result<(), SnapshotError> {
    let info = root.stat_at("")?.info;
    if info.uid != current_euid() || info.mode & 0o300 != 0o300 || info.mode & 0o022 != 0 {
        return Err(SnapshotError::Integrity);
    }
    Ok(())
}

/// Check the existing storage paths used by this publication without creating them.
pub(crate) fn preflight_bundle_storage(
    root: &Root,
    staged_inventory: impl FnOnce() -> Result<BundleInventory, SnapshotError>,
) -> Result<(), SnapshotError> {
    if let Some(snapshots) = optional_directory(root, "snapshots")? {
        verify_private_parent(&snapshots)?;
    } else {
        verify_storage_parent(root)?;
    }
    let Some(chunks_root) = optional_directory(root, "chunks")? else {
        return verify_storage_parent(root);
    };
    verify_storage_parent(&chunks_root)?;
    let Some(sha256) = optional_directory(&chunks_root, "sha256")? else {
        return Ok(());
    };
    verify_storage_parent(&sha256)?;

    let mut checked = BTreeSet::new();
    for file in staged_inventory()?.files {
        for piece in chunks::split(&file.bytes) {
            let hash = chunks::sha256(piece);
            if checked.insert(hash.clone())
                && let Some(shard) = optional_directory(&sha256, &hash[..2])?
            {
                verify_private_parent(&shard)?;
                if optional_directory(&shard, &hash)?.is_some() && read_chunk(root, &hash)? != piece
                {
                    return Err(SnapshotError::Integrity);
                }
            }
        }
    }
    Ok(())
}

fn publish_chunk(root: &Root, hash: &str, bytes: &[u8]) -> Result<(), SnapshotError> {
    let chunks_root = directory(&directory(root, "chunks", 0o755)?, "sha256", 0o755)?;
    let shard = directory(&chunks_root, &hash[..2], 0o700)?;
    verify_private_parent(&shard)?;
    match shard.open_dir(hash) {
        Ok(_) => {
            if read_chunk(root, hash)? != bytes {
                return Err(SnapshotError::Integrity);
            }
        }
        Err(FsafeError::Io { ref source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            if !publish_payload(&shard, hash, &[("data", bytes)])?
                && read_chunk(root, hash)? != bytes
            {
                return Err(SnapshotError::Integrity);
            }
        }
        Err(e) => return Err(e.into()),
    }
    Ok(())
}

impl SnapshotStore {
    /// Publish a captured ownership inventory after rechecking its pinned source.
    pub fn publish_bundle(
        &self,
        id: &str,
        inventory: &BundleInventory,
        created_at: DateTime<Utc>,
    ) -> Result<BundleSnapshotManifest, SnapshotError> {
        self.require_roots()?;
        if Path::new(&inventory.target.ownership_root) != self.ownership_path || !safe_name(id) {
            return Err(SnapshotError::Integrity);
        }
        inventory
            .verify_unchanged(&self.ownership)
            .map_err(|_| SnapshotError::Integrity)?;
        let manifest = BundleSnapshotManifest {
            schema_version: 2,
            storage_format: Some("content-addressed-chunks".into()),
            snapshot_id: id.into(),
            target: inventory.target.clone(),
            created_by_session_id: None,
            created_before_change_set_id: None,
            created_before_restore_id: None,
            created_at: created_at.to_rfc3339_opts(SecondsFormat::Millis, true),
            bundle_digest: inventory.bundle_digest.clone(),
            files: inventory.files.iter().map(|f| f.metadata.clone()).collect(),
            retention_class: "standard".into(),
            redaction_status: "not-required".into(),
            integrity_algorithm: "sha256".into(),
            complete: true,
        };
        check_manifest(&manifest, id, &inventory.target)?;
        let snapshots = directory(&self.root, "snapshots", 0o700)?;
        verify_private_parent(&snapshots)?;
        let temp = format!(".tmp-{}", uuid::Uuid::new_v4());
        snapshots.mkdir_at(&temp, 0o755)?;
        let mut renamed = false;
        let result = (|| {
            let stage = snapshots.open_dir(&temp)?;
            let objects = directory(&directory(&stage, "objects", 0o755)?, "sha256", 0o755)?;
            let mut descriptors = BTreeMap::new();
            for file in &inventory.files {
                if chunks::sha256(&file.bytes) != file.metadata.content_digest
                    || file.bytes.len() != file.metadata.byte_count
                {
                    return Err(SnapshotError::Integrity);
                }
                let (list, pieces) = chunks::encode(&file.bytes);
                for (hash, piece) in list.chunks.iter().zip(pieces) {
                    publish_chunk(&self.root, hash, piece)?;
                }
                let encoded = canonical(&list)?;
                if let Some(existing) =
                    descriptors.insert(file.metadata.content_digest.clone(), encoded.clone())
                {
                    if existing != encoded {
                        return Err(SnapshotError::Integrity);
                    }
                } else {
                    let shard = directory(&objects, &file.metadata.content_digest[..2], 0o755)?;
                    shard.write_atomic(&file.metadata.content_digest, &encoded, 0o644)?;
                }
            }
            let encoded = canonical(&manifest)?;
            stage.write_atomic("manifest.json", &encoded, 0o644)?;
            stage.write_atomic(
                "manifest.sha256",
                format!("{}\n", chunks::sha256(&encoded)).as_bytes(),
                0o644,
            )?;
            stage.seal_readonly()?;
            verify_bundle(&self.root, &stage, id, &inventory.target)?;
            stage.sync_tree("", SyncMode::StandardFsync)?;
            inventory
                .verify_unchanged(&self.ownership)
                .map_err(|_| SnapshotError::Integrity)?;
            self.require_roots()?;
            snapshots.rename_exclusive(&temp, id)?;
            renamed = true;
            snapshots.sync_dir(SyncMode::StandardFsync)?;
            Ok(())
        })();
        let cleanup = if renamed {
            Ok(())
        } else {
            snapshots
                .remove_sealed_tree(&temp)
                .map_err(SnapshotError::from)
        };
        cleanup?;
        result?;
        let (read, _) = self.read_bundle(id, &inventory.target)?;
        Ok(read)
    }

    /// Read and verify every object and its metadata before returning any file bytes.
    pub fn read_bundle(
        &self,
        id: &str,
        owner: &BundleIdentity,
    ) -> Result<(BundleSnapshotManifest, Vec<InventoryFile>), SnapshotError> {
        self.require_roots()?;
        if !safe_name(id) || Path::new(&owner.ownership_root) != self.ownership_path {
            return Err(SnapshotError::Integrity);
        }
        let snapshot = self.root.open_dir(&format!("snapshots/{id}"))?;
        verify_bundle(&self.root, &snapshot, id, owner)
    }
}

/// Verify a captured history bundle after its live ownership pathname has moved.
pub(crate) fn verify_captured_bundle(
    root: &Root,
    id: &str,
    target: &BundleIdentity,
) -> Result<(), SnapshotError> {
    if !safe_name(id) {
        return Err(SnapshotError::Integrity);
    }
    let snapshot = root.open_dir(&format!("snapshots/{id}"))?;
    verify_bundle(root, &snapshot, id, target).map(|_| ())
}

fn verify_bundle(
    root: &Root,
    snapshot: &Root,
    id: &str,
    owner: &BundleIdentity,
) -> Result<(BundleSnapshotManifest, Vec<InventoryFile>), SnapshotError> {
    let info = snapshot.stat_at("")?.info;
    if info.kind != FileKind::Directory || info.uid != current_euid() || info.mode & 0o7777 != 0o555
    {
        return Err(SnapshotError::Integrity);
    }
    let bytes = snapshot.read_file("manifest.json", 16 * 1024 * 1024)?;
    if snapshot.read_file("manifest.sha256", 65)?
        != format!("{}\n", chunks::sha256(&bytes)).as_bytes()
    {
        return Err(SnapshotError::Integrity);
    }
    let manifest: BundleSnapshotManifest = serde_json::from_slice(&bytes)?;
    if canonical(&manifest)? != bytes {
        return Err(SnapshotError::Integrity);
    }
    check_manifest(&manifest, id, owner)?;
    let mut expected = BTreeSet::from([
        "manifest.json".to_owned(),
        "manifest.sha256".to_owned(),
        "objects".to_owned(),
        "objects/sha256".to_owned(),
    ]);
    let mut files = Vec::new();
    for metadata in &manifest.files {
        let hash = &metadata.content_digest;
        let dir = format!("objects/sha256/{}", &hash[..2]);
        let path = format!("{dir}/{hash}");
        expected.insert(dir);
        expected.insert(path.clone());
        let data = if manifest.schema_version == 1 {
            let limit = u64::try_from(metadata.byte_count).map_err(|_| SnapshotError::Integrity)?;
            let data = snapshot.read_file(&path, limit)?;
            if data.len() != metadata.byte_count || chunks::sha256(&data) != *hash {
                return Err(SnapshotError::Integrity);
            }
            data
        } else {
            let bytes = snapshot.read_file(&path, 16 * 1024 * 1024)?;
            let list: ChunkList = serde_json::from_slice(&bytes)?;
            if canonical(&list)? != bytes || list.byte_count != metadata.byte_count {
                return Err(SnapshotError::Integrity);
            }
            chunks::decode(&list, hash, |h| {
                read_chunk(root, h).map_err(|_| chunks::ChunkError)
            })
            .map_err(|_| SnapshotError::Integrity)?
        };
        files.push(InventoryFile {
            metadata: metadata.clone(),
            bytes: data,
        });
    }
    let entries = snapshot.inventory()?;
    if entries.len() != expected.len() {
        return Err(SnapshotError::Integrity);
    }
    for entry in entries {
        if entry.info.uid != current_euid() || !expected.remove(&entry.path) {
            return Err(SnapshotError::Integrity);
        }
        let ok = match entry.info.kind {
            FileKind::Directory => entry.info.mode & 0o7777 == 0o555,
            FileKind::Regular => entry.info.mode & 0o7777 == 0o444 && entry.info.nlink == 1,
            _ => false,
        };
        if !ok {
            return Err(SnapshotError::Integrity);
        }
    }
    if !expected.is_empty() {
        return Err(SnapshotError::Integrity);
    }
    Ok((manifest, files))
}
