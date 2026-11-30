//! Atomic persistence of deactivated workflow origins.
use crate::reglock::Held;
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

const STATE_LIMIT: u64 = 1024 * 1024;

/// Stable origin derived from its provenance.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct OriginId(pub String);
impl OriginId {
    pub fn derive(
        scope: &str,
        source_kind: &str,
        provenance: &str,
        name: &str,
        workflow_id: &str,
        canonical_locator: &str,
    ) -> Self {
        let bytes = [
            scope,
            source_kind,
            provenance,
            name,
            workflow_id,
            canonical_locator,
        ]
        .join("\u{1f}");
        let hash = digest(&SHA256, bytes.as_bytes());
        let mut value = String::from("wfo_");
        for byte in hash.as_ref() {
            use std::fmt::Write;
            let _ = write!(&mut value, "{byte:02x}");
        }
        Self(value)
    }
}
/// Persisted deactivation information.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActivationRecord {
    pub reason: String,
}
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct State {
    schema_version: u32,
    deactivated: BTreeMap<OriginId, ActivationRecord>,
}
impl State {
    fn update(&mut self, origin: OriginId, record: Option<ActivationRecord>) {
        match record {
            Some(record) => {
                self.deactivated.insert(origin, record);
            }
            None => {
                self.deactivated.remove(&origin);
            }
        }
    }

    fn encode(&self) -> Result<Vec<u8>, ActivationError> {
        let bytes = serde_json::to_vec(self)?;
        if bytes.len() as u64 > STATE_LIMIT {
            return Err(ActivationError::StateTooLarge);
        }
        Ok(bytes)
    }
}
/// Activation storage error.
#[derive(Debug, thiserror::Error)]
pub enum ActivationError {
    #[error("activation lock is not held")]
    LockRequired,
    #[error("invalid activation data")]
    InvalidData,
    #[error("activation state exceeds the storage limit")]
    StateTooLarge,
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
/// Activation file located in a workflow state directory.
pub struct ActivationStore {
    root: PathBuf,
    pinned: Option<noko_fsafe::Root>,
}
impl ActivationStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            pinned: None,
        }
    }
    /// Retain the verified state directory for descriptor-relative activation operations.
    pub fn from_pinned(
        root: impl Into<PathBuf>,
        pinned: noko_fsafe::Root,
    ) -> Result<Self, ActivationError> {
        let store = Self {
            root: root.into(),
            pinned: Some(pinned),
        };
        store.verify_pinned()?;
        Ok(store)
    }
    fn verify_pinned(&self) -> Result<(), ActivationError> {
        if let Some(pinned) = &self.pinned
            && noko_fsafe::Root::open(&self.root, true, None)?.identity() != pinned.identity()
        {
            return Err(ActivationError::InvalidData);
        }
        Ok(())
    }
    pub fn lock_path(&self) -> PathBuf {
        self.root.join("activation.lock")
    }
    fn read_state(&self) -> Result<State, ActivationError> {
        if let Some(root) = &self.pinned {
            self.verify_pinned()?;
            let state = Self::read_state_at(root)?;
            self.verify_pinned()?;
            return Ok(state);
        }
        let root = match noko_fsafe::Root::open(&self.root, true, None) {
            Ok(root) => root,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(State {
                    schema_version: 1,
                    ..State::default()
                });
            }
            Err(error) => return Err(error.into()),
        };
        Self::read_state_at(&root)
    }
    fn read_state_at(root: &noko_fsafe::Root) -> Result<State, ActivationError> {
        let bytes = match root.read_file("activation.json", STATE_LIMIT) {
            Ok(bytes) => bytes,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(State {
                    schema_version: 1,
                    ..State::default()
                });
            }
            Err(error) => return Err(error.into()),
        };
        let state: State = serde_json::from_slice(&bytes)?;
        if state.schema_version != 1 {
            return Err(ActivationError::InvalidData);
        }
        Ok(state)
    }
    pub fn is_active(&self, origin: &OriginId) -> Result<bool, ActivationError> {
        Ok(!self.read_state()?.deactivated.contains_key(origin))
    }
    /// Read the exact prior deactivation record while holding the activation lock.
    pub fn record(
        &self,
        held: &Held,
        origin: &OriginId,
    ) -> Result<Option<ActivationRecord>, ActivationError> {
        if !held.activation(Path::new(&self.lock_path())) {
            return Err(ActivationError::LockRequired);
        }
        Ok(self.read_state()?.deactivated.get(origin).cloned())
    }
    /// Verify that every update can be persisted in the order it will be applied.
    pub(crate) fn validate_updates(
        &self,
        held: &Held,
        updates: &[(OriginId, Option<ActivationRecord>)],
    ) -> Result<(), ActivationError> {
        if !held.activation(Path::new(&self.lock_path())) {
            return Err(ActivationError::LockRequired);
        }
        let mut state = self.read_state()?;
        for (origin, record) in updates {
            state.update(origin.clone(), record.clone());
            state.encode()?;
        }
        Ok(())
    }

    pub fn set(
        &self,
        held: &Held,
        origin: OriginId,
        record: Option<ActivationRecord>,
    ) -> Result<(), ActivationError> {
        if !held.activation(Path::new(&self.lock_path())) {
            return Err(ActivationError::LockRequired);
        }
        let mut state = self.read_state()?;
        state.update(origin, record);
        let bytes = state.encode()?;
        if let Some(root) = &self.pinned {
            self.verify_pinned()?;
            root.write_atomic("activation.json", &bytes, 0o600)?;
            self.verify_pinned()?;
        } else {
            let root = noko_fsafe::Root::open(&self.root, true, None)?;
            root.write_atomic("activation.json", &bytes, 0o600)?;
        }
        Ok(())
    }
}
