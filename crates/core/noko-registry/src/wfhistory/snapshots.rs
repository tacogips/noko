//! Immutable content-addressed workflow history snapshots.
mod bundle;
mod operations;
use super::chunks::{self, ChunkList};
pub use bundle::BundleSnapshotManifest;
pub(crate) use bundle::{preflight_bundle_storage, verify_captured_bundle, verify_storage_parent};
use noko_fsafe::{FileKind, FsafeError, Root, SyncMode, current_euid};
use serde::{Deserialize, Serialize};
use std::path::{Component, Path, PathBuf};

/// Snapshot storage failure, including any integrity mismatch.
#[derive(Debug, thiserror::Error)]
pub enum SnapshotError {
    #[error("snapshot storage error: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("snapshot serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid or corrupt snapshot")]
    Integrity,
    /// The requested snapshot cursor does not exist.
    #[error("SNAPSHOT_NOT_FOUND")]
    NotFound,
    /// A paging parameter is invalid.
    #[error("invalid snapshot paging parameter")]
    InvalidPaging,
}

/// A single history-owned file and its schema-2 chunk references.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SnapshotManifest {
    pub schema: u32,
    pub id: String,
    pub owner: String,
    pub path: String,
    pub digest: String,
    pub content: ChunkList,
}

/// An existing history root pinned beneath its scope and outside its ownership root.
pub struct SnapshotStore {
    root: Root,
    history_path: PathBuf,
    scope: Root,
    scope_path: PathBuf,
    ownership: Root,
    ownership_path: PathBuf,
}

fn absolute_normal(path: &Path) -> bool {
    path.is_absolute()
        && path
            .components()
            .all(|component| matches!(component, Component::RootDir | Component::Normal(_)))
}

fn check_path(path: &Path, pinned: &Root) -> Result<(), SnapshotError> {
    pinned.require_identity()?;
    if Root::open(path, true, None)?.identity() != pinned.identity() {
        return Err(SnapshotError::Integrity);
    }
    Ok(())
}

/// Whether a snapshot cursor is a safe path component.
#[must_use]
pub fn is_safe_snapshot_cursor(value: &str) -> bool {
    !value.is_empty()
        && !value.contains('/')
        && !value.contains("..")
        && !value.chars().any(char::is_control)
}

fn safe_name(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn directory(root: &Root, name: &str, mode: u32) -> Result<Root, SnapshotError> {
    match root.mkdir_at(name, mode) {
        Ok(()) | Err(FsafeError::AlreadyExists) => (),
        Err(FsafeError::Io { ref source, .. })
            if source.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    Ok(root.open_dir(name)?)
}
fn verify_private_parent(root: &Root) -> Result<(), SnapshotError> {
    let info = root.stat_at("")?.info;
    if info.kind != FileKind::Directory || info.uid != current_euid() || info.mode & 0o7777 != 0o700
    {
        return Err(SnapshotError::Integrity);
    }
    Ok(())
}
// Stage public-mode data in an owner-only parent until it is sealed.
fn publish_payload(
    root: &Root,
    name: &str,
    files: &[(&str, &[u8])],
) -> Result<bool, SnapshotError> {
    let temp = format!(".tmp-{}", uuid::Uuid::new_v4());
    verify_private_parent(root)?;
    root.mkdir_at(&temp, 0o755)?;
    let mut renamed = false;
    let result = (|| {
        let payload = root.open_dir(&temp)?;
        for (path, data) in files {
            payload.write_atomic(path, data, 0o644)?;
        }
        payload.seal_readonly()?;
        let info = payload.stat_at("")?.info;
        if info.kind != FileKind::Directory
            || info.mode & 0o7777 != 0o555
            || payload.inventory()?.len() != files.len()
        {
            return Err(SnapshotError::Integrity);
        }
        for (path, data) in files {
            let info = payload.stat_at(path)?.info;
            let limit = u64::try_from(data.len()).map_err(|_| SnapshotError::Integrity)?;
            if info.kind != FileKind::Regular
                || info.mode & 0o7777 != 0o444
                || info.nlink != 1
                || payload.read_file(path, limit)? != *data
            {
                return Err(SnapshotError::Integrity);
            }
        }
        payload.sync_tree("", SyncMode::StandardFsync)?;
        match root.rename_exclusive(&temp, name) {
            Ok(()) => {
                renamed = true;
                root.sync_dir(SyncMode::StandardFsync)?;
                Ok(true)
            }
            Err(FsafeError::AlreadyExists) => Ok(false),
            Err(e) => Err(e.into()),
        }
    })();
    let cleanup = if renamed {
        Ok(())
    } else {
        root.remove_sealed_tree(&temp).map_err(SnapshotError::from)
    };
    match (result, cleanup) {
        (_, Err(e)) => Err(e),
        (result, Ok(())) => result,
    }
}
fn hash_name(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn read_chunk(root: &Root, hash: &str) -> Result<Vec<u8>, SnapshotError> {
    if !hash_name(hash) {
        return Err(SnapshotError::Integrity);
    }
    let dir = root.open_dir(&format!("chunks/sha256/{}/{hash}", &hash[..2]))?;
    let dir_info = dir.stat_at("")?.info;
    let file_info = dir.stat_at("data")?.info;
    if dir_info.kind != FileKind::Directory
        || dir_info.uid != current_euid()
        || file_info.uid != current_euid()
        || dir_info.mode & 0o7777 != 0o555
        || file_info.kind != FileKind::Regular
        || file_info.mode & 0o7777 != 0o444
        || file_info.nlink != 1
        || dir.inventory()?.len() != 1
    {
        return Err(SnapshotError::Integrity);
    }
    let bytes = dir.read_file("data", 16384)?;
    if chunks::sha256(&bytes) != hash {
        return Err(SnapshotError::Integrity);
    }
    Ok(bytes)
}
impl SnapshotStore {
    /// Open existing, disjoint history and ownership roots beneath an existing scope.
    /// All paths must be absolute and every component is opened without symlinks.
    pub fn open(scope: &Path, history: &Path, ownership: &Path) -> Result<Self, SnapshotError> {
        if !absolute_normal(scope)
            || !absolute_normal(history)
            || !absolute_normal(ownership)
            || !history.starts_with(scope)
            || history.starts_with(ownership)
            || ownership.starts_with(history)
        {
            return Err(SnapshotError::Integrity);
        }
        let scope_root = Root::open(scope, true, None)?;
        let relative = history
            .strip_prefix(scope)
            .map_err(|_| SnapshotError::Integrity)?
            .to_str()
            .ok_or(SnapshotError::Integrity)?;
        let history_root = scope_root.open_dir(relative)?;
        let ownership_root = Root::open(ownership, true, None)?;
        let store = Self {
            root: history_root,
            history_path: history.to_owned(),
            scope: scope_root,
            scope_path: scope.to_owned(),
            ownership: ownership_root,
            ownership_path: ownership.to_owned(),
        };
        store.require_roots()?;
        Ok(store)
    }

    fn require_roots(&self) -> Result<(), SnapshotError> {
        check_path(&self.scope_path, &self.scope)?;
        check_path(&self.history_path, &self.root)?;
        check_path(&self.ownership_path, &self.ownership)
    }

    /// Publish a one-file snapshot. Existing chunks are verified and never overwritten.
    pub fn publish(
        &self,
        id: &str,
        owner: &str,
        path: &str,
        bytes: &[u8],
    ) -> Result<SnapshotManifest, SnapshotError> {
        self.require_roots()?;
        if !safe_name(id) || !safe_name(owner) || !safe_name(path) {
            return Err(SnapshotError::Integrity);
        }
        let (content, pieces) = chunks::encode(bytes);
        let manifest = SnapshotManifest {
            schema: 2,
            id: id.into(),
            owner: owner.into(),
            path: path.into(),
            digest: chunks::sha256(bytes),
            content,
        };
        let snapshots = directory(&self.root, "snapshots", 0o700)?;
        verify_private_parent(&snapshots)?;
        let chunks_root = directory(&directory(&self.root, "chunks", 0o755)?, "sha256", 0o755)?;
        for (hash, piece) in manifest.content.chunks.iter().zip(pieces) {
            let shard = directory(&chunks_root, &hash[..2], 0o700)?;
            verify_private_parent(&shard)?;
            match shard.open_dir(hash) {
                Ok(_) => {
                    if read_chunk(&self.root, hash)? != piece {
                        return Err(SnapshotError::Integrity);
                    }
                }
                Err(FsafeError::Io { ref source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    if !publish_payload(&shard, hash, &[("data", piece)])?
                        && read_chunk(&self.root, hash)? != piece
                    {
                        return Err(SnapshotError::Integrity);
                    }
                }
                Err(e) => return Err(e.into()),
            }
        }
        let encoded = serde_json::to_vec(&manifest)?;
        let sidecar = format!("{}\n", chunks::sha256(&encoded));
        if !publish_payload(
            &snapshots,
            id,
            &[
                ("manifest.json", &encoded),
                ("manifest.sha256", sidecar.as_bytes()),
            ],
        )? {
            return Err(FsafeError::AlreadyExists.into());
        }
        Ok(manifest)
    }

    /// Read and verify the canonical manifest, chunk identities and whole-file digest.
    pub fn read(
        &self,
        id: &str,
        owner: &str,
    ) -> Result<(SnapshotManifest, Vec<u8>), SnapshotError> {
        self.require_roots()?;
        if !safe_name(id) || !safe_name(owner) {
            return Err(SnapshotError::Integrity);
        }
        let snapshot = self.root.open_dir(&format!("snapshots/{id}"))?;
        let info = snapshot.stat_at("")?.info;
        if info.kind != FileKind::Directory
            || info.mode & 0o7777 != 0o555
            || snapshot.inventory()?.len() != 2
        {
            return Err(SnapshotError::Integrity);
        }
        for name in ["manifest.json", "manifest.sha256"] {
            let info = snapshot.stat_at(name)?.info;
            if info.kind != FileKind::Regular || info.mode & 0o7777 != 0o444 || info.nlink != 1 {
                return Err(SnapshotError::Integrity);
            }
        }
        let bytes = snapshot.read_file("manifest.json", 16 * 1024 * 1024)?;
        if snapshot.read_file("manifest.sha256", 65)?
            != format!("{}\n", chunks::sha256(&bytes)).as_bytes()
        {
            return Err(SnapshotError::Integrity);
        }
        let manifest: SnapshotManifest = serde_json::from_slice(&bytes)?;
        if serde_json::to_vec(&manifest)? != bytes
            || manifest.schema != 2
            || manifest.id != id
            || manifest.owner != owner
            || !safe_name(&manifest.path)
            || !hash_name(&manifest.digest)
        {
            return Err(SnapshotError::Integrity);
        }
        let data = chunks::decode(&manifest.content, &manifest.digest, |hash| {
            read_chunk(&self.root, hash).map_err(|_| chunks::ChunkError)
        })
        .map_err(|_| SnapshotError::Integrity)?;
        Ok((manifest, data))
    }
}
