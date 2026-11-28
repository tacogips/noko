//! Storage interfaces independent of any persistence backend.
use crate::model::{
    InvocationKey, NestedInvocation, NestedInvocationPhase, NestedReservation, SessionId,
    SessionSnapshot,
};
use std::{collections::BTreeMap, path::PathBuf, sync::RwLock};

/// Storage errors shared by in-memory and persistent implementations.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("record not found")]
    NotFound,
    #[error("invalid identifier")]
    InvalidId,
    #[error("schema generation {stamped_generation} at {path:?} requires manual discard")]
    IncompatibleSchemaRequiresManualDiscard {
        path: PathBuf,
        stamped_generation: u32,
    },
    #[error("failed to remove {path:?} (partial: {partial}): {source}")]
    DiscardRemovalFailed {
        path: PathBuf,
        partial: bool,
        source: std::io::Error,
    },
    #[error("orphan sidecars present at {path:?}")]
    OrphanSidecarsPresent { path: PathBuf },
    #[error("cancellation pending")]
    CancellationPending,
    #[error("terminal snapshot conflict")]
    TerminalSnapshotConflict,
    #[error("family deletion blocked: {reason}")]
    FamilyDeletionBlocked { reason: String },
    #[error("invocation conflict")]
    InvocationConflict,
    #[error("digest mismatch")]
    DigestMismatch,
    #[error("concurrent probe mutation")]
    ConcurrentProbeMutation,
    #[error("schema generation {found} exceeds supported maximum {max_supported}")]
    FutureSchemaVersion { found: u32, max_supported: u32 },
    #[error("invalid {field} limit {value}; expected {min}..={max}")]
    InvalidLimit {
        field: &'static str,
        value: usize,
        min: usize,
        max: usize,
    },
    #[error("invalid history: {0}")]
    InvalidHistory(String),
    #[error("storage backend: {0}")]
    Backend(String),
}
/// Read and save session snapshots.
pub trait SessionStore: Send + Sync {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>;
}
/// Operations within a caller-owned transaction.
pub trait RuntimeTx {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError>;
    fn load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn delete_family_tx(&mut self, family_ids: &[SessionId]) -> Result<u64, StoreError>;
}
/// Read-only snapshot loading interface.
pub trait NestedInvocationStore: Send + Sync {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError>;
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError>;
}
/// Read-only snapshot loading interface.
pub trait SnapshotLoader {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
}
/// Thread-safe process-local snapshot store.
#[derive(Debug, Default)]
pub struct MemStore {
    snapshots: RwLock<BTreeMap<SessionId, SessionSnapshot>>,
    invocations: RwLock<BTreeMap<InvocationKey, NestedInvocation>>,
}
impl MemStore {
    /// Construct an empty store.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }
}
impl SessionStore for MemStore {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.snapshots
            .read()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?
            .get(id)
            .cloned()
            .ok_or(StoreError::NotFound)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        self.snapshots
            .write()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?
            .insert(snapshot.session_id.clone(), snapshot.clone());
        Ok(())
    }
}
impl SnapshotLoader for MemStore {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        SessionStore::load(self, id)
    }
}

impl NestedInvocationStore for MemStore {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError> {
        let mut entries = self
            .invocations
            .write()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?;
        if let Some(existing) = entries.get(&request.key) {
            return if existing.reservation == *request {
                Ok(existing.clone())
            } else {
                Err(StoreError::InvocationConflict)
            };
        }
        let invocation = NestedInvocation {
            reservation: request.clone(),
            phase: NestedInvocationPhase::Prepared,
        };
        entries.insert(request.key.clone(), invocation.clone());
        Ok(invocation)
    }
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError> {
        Ok(self
            .invocations
            .read()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?
            .get(key)
            .cloned())
    }
}
