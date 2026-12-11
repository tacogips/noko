//! Durable, immutable owner bindings for user-scoped catalog origins.
use std::{collections::BTreeMap, path::PathBuf};

use noko_flock::{LockKey, LockMode, LockRegistry};
use serde::{Deserialize, Serialize};

const LIMIT: u64 = 1024 * 1024;

/// Failures reading or writing catalog ownership records.
#[derive(Debug, thiserror::Error)]
pub enum OwnerError {
    #[error("invalid catalog owner data")]
    InvalidData,
    #[error("catalog owner lock is busy")]
    Busy,
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

/// A persistent binding also records the operation that established it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerBinding {
    pub principal_id: String,
    pub operation: String,
    /// Historical definition digest, retained for compatibility; ownership is origin-bound.
    #[serde(default)]
    pub definition_digest: Option<String>,
}

/// Origin-keyed ownership store. Callers authenticate principals before binding.
pub struct CatalogOwnerStore {
    root: PathBuf,
}

impl CatalogOwnerStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    fn read(&self) -> Result<BTreeMap<String, OwnerBinding>, OwnerError> {
        let root = match noko_fsafe::Root::open(&self.root, true, None) {
            Ok(root) => root,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(BTreeMap::new());
            }
            Err(error) => return Err(error.into()),
        };
        let bytes = match root.read_file("owners.json", LIMIT) {
            Ok(bytes) => bytes,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(BTreeMap::new());
            }
            Err(error) => return Err(error.into()),
        };
        Ok(serde_json::from_slice(&bytes)?)
    }

    pub fn owner(&self, origin: &str) -> Result<Option<OwnerBinding>, OwnerError> {
        Ok(self.read()?.remove(origin))
    }

    /// Bind an unowned origin once; an existing binding is never overwritten.
    pub fn bind_owner(
        &self,
        origin: &str,
        principal_id: &str,
        definition_digest: &str,
    ) -> Result<OwnerBinding, OwnerError> {
        if origin.is_empty() || principal_id.is_empty() || definition_digest.is_empty() {
            return Err(OwnerError::InvalidData);
        }
        noko_fsafe::ensure_private_dir(&self.root, &Default::default())?;
        let registry = LockRegistry::new();
        let _guard = registry
            .try_acquire(
                LockKey::new(self.root.join("owners.lock")),
                LockMode::Exclusive,
                None,
            )?
            .ok_or(OwnerError::Busy)?;
        let mut owners = self.read()?;
        if let Some(existing) = owners.get(origin) {
            return Ok(existing.clone());
        }
        let binding = OwnerBinding {
            principal_id: principal_id.to_owned(),
            operation: "bind_owner".into(),
            definition_digest: Some(definition_digest.to_owned()),
        };
        owners.insert(origin.to_owned(), binding.clone());
        let bytes = serde_json::to_vec(&owners)?;
        if bytes.len() as u64 > LIMIT {
            return Err(OwnerError::InvalidData);
        }
        noko_fsafe::Root::open(&self.root, true, None)?.write_atomic(
            "owners.json",
            &bytes,
            0o600,
        )?;
        Ok(binding)
    }
}

impl crate::catalog::Catalog {
    /// Store associated with this catalog's user-scope origins.
    pub fn owner_store(&self) -> CatalogOwnerStore {
        CatalogOwnerStore::new(self.home.join("catalog-owners"))
    }
}
