//! Cross-process locking and atomic, canonical JSON persistence.
use std::path::{Path, PathBuf};

use noko_flock::{HeldToken, LockGuard, LockKey, LockMode, LockRegistry};
use noko_fsafe::Root;
use serde::{Serialize, de::DeserializeOwned};
use tokio_util::sync::CancellationToken;

/// Maximum encoded snapshot size.
pub const MAX_SNAPSHOT_BYTES: usize = 512 * 1024 * 1024;

/// Maximum number of simultaneously leased jobs across the whole store.
pub const MAX_LEASED_JOBS: usize = 32;

/// An explicitly re-entrant, cross-process exclusive lock for a store.
#[derive(Clone)]
pub struct StoreLock {
    key: LockKey,
    registry: LockRegistry,
}

impl StoreLock {
    /// Use the lock file adjacent to the snapshot.
    pub fn new(path: &Path, registry: LockRegistry) -> Self {
        let mut name = path.as_os_str().to_owned();
        name.push(".lock");
        Self {
            key: LockKey::new(PathBuf::from(name)),
            registry,
        }
    }

    /// Acquire the lock, optionally re-entering an existing holder.
    pub async fn acquire(
        &self,
        held: Option<&HeldToken>,
        cancel: CancellationToken,
    ) -> Result<LockGuard, noko_flock::FlockError> {
        self.registry
            .acquire(self.key.clone(), LockMode::Exclusive, held, cancel)
            .await
    }
}

/// Pinned parent and filename for bounded, atomic snapshot operations.
pub struct SnapshotStore {
    root: Root,
    name: String,
}

impl SnapshotStore {
    /// Pin the parent, rejecting symlinks in every path component.
    pub fn open(path: &Path) -> Result<Self, Box<dyn std::error::Error + Send + Sync>> {
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or("invalid snapshot filename")?
            .to_owned();
        Ok(Self {
            root: Root::open(parent, true, None)?,
            name,
        })
    }

    /// Read an existing bounded snapshot without following symlinks.
    pub fn load<T: DeserializeOwned>(&self) -> Result<T, Box<dyn std::error::Error + Send + Sync>> {
        let bytes = self.root.read_file(&self.name, MAX_SNAPSHOT_BYTES as u64)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    /// Serialize a snapshot with all object keys sorted, exactly as `save` writes it.
    pub fn encode<T: Serialize>(
        value: &T,
    ) -> Result<Vec<u8>, Box<dyn std::error::Error + Send + Sync>> {
        let mut value = serde_json::to_value(value)?;
        value.sort_all_objects();
        Ok(serde_json::to_vec(&value)?)
    }

    /// Durably replace the snapshot with already encoded bytes (mode 0600).
    pub fn save_encoded(
        &self,
        bytes: &[u8],
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        if bytes.len() > MAX_SNAPSHOT_BYTES {
            return Err("snapshot capacity exceeded".into());
        }
        self.root.write_atomic(&self.name, bytes, 0o600)?;
        Ok(())
    }

    /// Sort all object keys and durably replace the snapshot with mode 0600.
    pub fn save<T: Serialize>(
        &self,
        value: &T,
    ) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        self.save_encoded(&Self::encode(value)?)
    }
}

/// Reject a snapshot that exceeds the fixed controller capacity limits.
pub fn validate_capacity(
    jobs: &[crate::model::Job],
    worker_count: usize,
) -> Result<(), &'static str> {
    if jobs.len() > 10_000
        || worker_count > 1_024
        || jobs
            .iter()
            .filter(|job| job.status == crate::model::JobStatus::Leased)
            .count()
            > MAX_LEASED_JOBS
    {
        return Err("store capacity exceeded");
    }
    for job in jobs {
        if serde_json::to_vec(job).map_err(|_| "invalid job")?.len() > 5 * 1024 * 1024 {
            return Err("store capacity exceeded");
        }
    }
    Ok(())
}

/// Unacknowledged cancelled claims cannot be archived.
#[must_use]
pub fn archive_eligible(job: &crate::model::Job) -> bool {
    !(job.status == crate::model::JobStatus::Cancelled
        && job.lease.is_some()
        && job.stopped_at.is_none())
}
