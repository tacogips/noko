//! Private plugin registration records and their atomic on-disk index.

mod record;
mod storage;
mod suppression;

use std::collections::BTreeMap;

use noko_fsafe::FsafeError;
use serde::{Deserialize, Serialize, ser::SerializeStruct};
use thiserror::Error;

use crate::manifest::PluginId;

pub use record::{ManifestDigest, PluginRecord, PluginSource, PluginTrustTier};
pub use storage::{PluginStoragePaths, PluginStore};

pub(crate) const INSTALLED_DIR: &str = "installed";
pub(crate) const INSTALLED_JOURNAL: &str = ".installed-transaction.json";
const SCHEMA_VERSION: u32 = 1;
const MAX_RECORDS: usize = 4096;

/// Maximum on-disk size of the plugin registry index.
pub const MAX_REGISTRY_BYTES: u64 = 4 * 1024 * 1024;

/// Storage and record validation failures.
#[derive(Debug, Error)]
#[non_exhaustive]
pub enum RegistryError {
    #[error("plugin registry filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("plugin registry lock: {0}")]
    Lock(#[from] noko_flock::FlockError),
    #[error(
        "plugin registry lock timed out while an installed transaction was active; the installed build may be waiting on registry access"
    )]
    LockTimeout,
    #[error("invalid plugin registry storage")]
    InvalidStorage,
    #[error("invalid plugin registry document")]
    InvalidDocument,
    #[error("invalid plugin registry record")]
    InvalidRecord,
    #[error("duplicate plugin registry record")]
    DuplicateRecord,
    #[error("plugin installation recovery is required")]
    PendingInstalledTransaction,
    #[error("plugin registry publication could not be confirmed")]
    PublicationUncertain(#[source] Box<RegistryError>),
    #[error("plugin registry exceeds its size limit")]
    Limit,
}

/// A plugin registry view sorted by plugin identifier.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct RegistrySnapshot {
    records: BTreeMap<PluginId, PluginRecord>,
}

impl RegistrySnapshot {
    /// Return all plugin records in ascending ID order.
    pub fn records(&self) -> impl ExactSizeIterator<Item = &PluginRecord> {
        self.records.values()
    }

    /// Look up a record by its validated identifier.
    pub fn get(&self, id: &PluginId) -> Option<&PluginRecord> {
        self.records.get(id)
    }

    /// Look up a record for modification inside a store update.
    pub fn get_mut(&mut self, id: &PluginId) -> Option<&mut PluginRecord> {
        self.records.get_mut(id)
    }

    /// Add a record whose identifier is not already registered.
    pub fn insert(&mut self, record: PluginRecord) -> Result<(), RegistryError> {
        if self.records.len() == MAX_RECORDS {
            return Err(RegistryError::Limit);
        }
        let std::collections::btree_map::Entry::Vacant(slot) =
            self.records.entry(record.id().clone())
        else {
            return Err(RegistryError::DuplicateRecord);
        };
        slot.insert(record);
        Ok(())
    }

    /// Remove metadata for an identifier. This does not delete any paths.
    pub fn remove(&mut self, id: &PluginId) -> Option<PluginRecord> {
        self.records.remove(id)
    }

    fn decode(bytes: &[u8], root: &std::path::Path) -> Result<Self, RegistryError> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Document {
            records: Vec<PluginRecord>,
            version: u32,
        }

        let document: Document =
            serde_json::from_slice(bytes).map_err(|_| RegistryError::InvalidDocument)?;
        if document.version != SCHEMA_VERSION {
            return Err(RegistryError::InvalidDocument);
        }
        if document.records.len() > MAX_RECORDS {
            return Err(RegistryError::Limit);
        }
        let mut snapshot = Self::default();
        for record in document.records {
            record.validate_in(root)?;
            snapshot.insert(record)?;
        }
        Ok(snapshot)
    }

    fn encode(&self, root: &std::path::Path) -> Result<Vec<u8>, RegistryError> {
        for (id, record) in &self.records {
            if record.id() != id {
                return Err(RegistryError::InvalidRecord);
            }
            record.validate_in(root)?;
        }
        let mut bytes = serde_json::to_vec(self).map_err(|_| RegistryError::InvalidDocument)?;
        if bytes.len() as u64 >= MAX_REGISTRY_BYTES {
            return Err(RegistryError::Limit);
        }
        bytes.push(b'\n');
        Ok(bytes)
    }
}

impl Serialize for RegistrySnapshot {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut document = serializer.serialize_struct("PluginRegistry", 2)?;
        document.serialize_field("records", &self.records().collect::<Vec<_>>())?;
        document.serialize_field("version", &SCHEMA_VERSION)?;
        document.end()
    }
}
