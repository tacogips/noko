//! Storage interfaces independent of any persistence backend.
use crate::model::{
    AcceptedReviewReceipt, ExecutionId, InvocationKey, NestedInvocation, NestedInvocationPhase,
    NestedReservation, SessionId, SessionSnapshot, WorkflowMessage,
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
/// Persistence contract selected before a runner starts writing or dispatching.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecutionPersistence {
    /// Ordinary local execution without durable attempt fencing.
    Local,
    /// Owner-bound execution requiring durable attempt proof.
    Durable,
}

/// Read and save session snapshots.
pub trait SessionStore: Send + Sync {
    /// Check the durable parent fanout reservation for this child.
    fn is_fanout_child(&self, _snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        Ok(false)
    }
    /// Return the owner-bound Git finalization capability, when available.
    fn git_finalization_store(&self) -> Option<&dyn crate::GitFinalizationStore> {
        None
    }
    /// Select the persistence contract for the entire run. Owner-bound wrappers
    /// must explicitly select durable execution; failures never change this choice.
    fn execution_persistence(&self) -> ExecutionPersistence {
        ExecutionPersistence::Local
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>;
    /// Merge queued manager messages at a settled step boundary.
    fn merge_queued_manager_messages(
        &self,
        _snapshot: &mut SessionSnapshot,
    ) -> Result<(), StoreError> {
        Ok(())
    }
    /// Reserve a durable fence before dispatching a proof-aware attempt.
    fn reserve_attempt_proof(
        &self,
        _session: &SessionId,
        _execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("attempt proof unsupported".into()))
    }
    /// Record a proven stop for the exact reserved attempt.
    fn settle_attempt_proof(
        &self,
        _session: &SessionId,
        _execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("attempt proof unsupported".into()))
    }
    /// Read acceptance from publisher-owned durable state, never execution metadata.
    fn review_receipt(
        &self,
        _session: &SessionId,
        _execution: &ExecutionId,
    ) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
        Ok(None)
    }
}
/// A distinct trusted capability to publish a checked review atomically.
pub trait ReviewPublisher: Send + Sync {
    /// Atomically save a validated stage and its publisher-owned identity witness.
    fn save_review_stage(
        &self,
        _snapshot: &SessionSnapshot,
        _execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("review staging unsupported".into()))
    }
    /// Verify the exact staged execution was saved by the trusted publisher.
    fn check_review_stage(
        &self,
        _snapshot: &SessionSnapshot,
        _execution: &ExecutionId,
    ) -> Result<bool, StoreError> {
        Ok(false)
    }
    /// Atomically publish a checked review receipt with its completed snapshot.
    fn save_published_review(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
        receipt: &AcceptedReviewReceipt,
    ) -> Result<(), StoreError>;
}
/// An exact publisher-owned receipt read while preparing a rerun.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReviewReceiptBinding {
    pub session_id: SessionId,
    pub execution_id: ExecutionId,
    pub receipt: Option<AcceptedReviewReceipt>,
}
/// A caller-validated rerun and the exact source state used to prepare it.
///
/// The caller must validate history selection and all four SHA-256 history
/// commitments before constructing this request. The store atomically revalidates
/// the owner-bound source and complete transitive provenance read set before saving.
#[derive(Debug, Clone, PartialEq)]
pub struct RerunCommit {
    pub expected_source: SessionSnapshot,
    /// Exact snapshots of every transitive provenance ancestor, without extras.
    pub expected_ancestors: Vec<SessionSnapshot>,
    /// Source execution IDs whose provenance closure must be fenced.
    pub selected_execution_ids: Vec<ExecutionId>,
    /// Source executions read for review replay, independent of the preserved prefix.
    pub review_execution_ids: Vec<ExecutionId>,
    /// Original publisher-owned review receipts read during replay.
    pub expected_review_receipts: Vec<ReviewReceiptBinding>,
    /// Whether history preservation was requested, even for an empty prefix.
    pub preserve_history: bool,
    pub destination: SessionSnapshot,
    pub owner: String,
    pub workflow_name: String,
}
/// Atomically revalidate the source and create an owner-bound rerun snapshot.
pub trait RerunStore: Send + Sync {
    fn commit_rerun(&self, commit: &RerunCommit) -> Result<(), StoreError>;
}
/// Operations within a caller-owned transaction.
pub trait RuntimeTx {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError>;
    fn load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn delete_family_tx(&mut self, family_ids: &[SessionId]) -> Result<u64, StoreError>;
}
/// Journal mutation paired with a parent snapshot.
#[derive(Debug, Clone, PartialEq)]
pub enum NestedJournalUpdate {
    Reserve(NestedReservation),
    Deliver {
        key: InvocationKey,
        message: WorkflowMessage,
    },
}
/// Atomic parent snapshot and nested journal update.
#[derive(Debug, Clone, PartialEq)]
pub struct NestedPublicationCommit {
    pub parent_snapshot: SessionSnapshot,
    pub update: NestedJournalUpdate,
}
fn unsupported<T>() -> Result<T, StoreError> {
    Err(StoreError::Backend(
        "unsupported nested store operation".into(),
    ))
}
/// Nested invocation journal.
pub trait NestedInvocationStore: Send + Sync {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError>;
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError>;
    fn list_by_parent(&self, _parent: &SessionId) -> Result<Vec<NestedInvocation>, StoreError> {
        unsupported()
    }
    fn ensure_child_allowed(&self, _key: &InvocationKey) -> Result<(), StoreError> {
        unsupported()
    }
    fn attach(
        &self,
        _key: &InvocationKey,
        _root: &SessionId,
        _role: &str,
        _bytes: &[u8],
    ) -> Result<String, StoreError> {
        unsupported()
    }
    fn hydrate(&self, _key: &InvocationKey, _role: &str) -> Result<Vec<u8>, StoreError> {
        unsupported()
    }
    fn require_recovery(
        &self,
        _key: &InvocationKey,
        _reason: &str,
    ) -> Result<NestedInvocation, StoreError> {
        unsupported()
    }
    fn record_child_terminal(
        &self,
        _key: &InvocationKey,
        _root_session_id: &SessionId,
        _terminal_receipt_bytes: &[u8],
    ) -> Result<NestedInvocation, StoreError> {
        unsupported()
    }
    fn commit_nested_publication(
        &self,
        _commit: &NestedPublicationCommit,
    ) -> Result<bool, StoreError> {
        unsupported()
    }
}
/// Read-only snapshot loading interface.
pub trait SnapshotLoader {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn list_child_snapshots(
        &self,
        _parent_id: &SessionId,
    ) -> Result<Vec<SessionSnapshot>, StoreError> {
        unsupported()
    }
}
#[derive(Debug, Default)]
struct MemState {
    snapshots: BTreeMap<SessionId, SessionSnapshot>,
    review_receipts: BTreeMap<(SessionId, ExecutionId), AcceptedReviewReceipt>,
    review_stages: BTreeMap<(SessionId, ExecutionId), crate::model::StepExecution>,
    invocations: BTreeMap<InvocationKey, NestedInvocation>,
    payloads: BTreeMap<(InvocationKey, String), (SessionId, String, Vec<u8>)>,
}
/// Thread-safe process-local snapshot store.
#[derive(Debug, Default)]
pub struct MemStore {
    state: RwLock<MemState>,
}
fn lock_error<T>(_: T) -> StoreError {
    StoreError::Backend("store lock poisoned".into())
}
fn digest(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn reserve_entry(
    state: &mut MemState,
    request: &NestedReservation,
) -> Result<NestedInvocation, StoreError> {
    if request.key
        != InvocationKey::derive(
            &request.parent_session_id,
            &request.source_step_execution_id,
            &request.branch_id,
        )
    {
        return Err(StoreError::InvocationConflict);
    }
    if let Some(entry) = state.invocations.get(&request.key) {
        return if entry.reservation == *request {
            Ok(entry.clone())
        } else {
            Err(StoreError::InvocationConflict)
        };
    }
    let entry = NestedInvocation {
        reservation: request.clone(),
        phase: NestedInvocationPhase::Prepared,
        recovery_reason: None,
        terminal_receipt_digest: None,
    };
    state.invocations.insert(request.key.clone(), entry.clone());
    Ok(entry)
}
impl MemStore {
    /// Construct an empty store.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }
}
impl SessionStore for MemStore {
    fn is_fanout_child(&self, snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        let Some(parent) = &snapshot.parent_session_id else {
            return Ok(false);
        };
        Ok(self
            .state
            .read()
            .map_err(lock_error)?
            .invocations
            .values()
            .any(|entry| {
                &entry.reservation.parent_session_id == parent
                    && entry.reservation.child_session_id == snapshot.session_id
                    && entry.reservation.kind == crate::NestedInvocationKind::Fanout
            }))
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.state
            .read()
            .map_err(lock_error)?
            .snapshots
            .get(id)
            .cloned()
            .ok_or(StoreError::NotFound)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        self.state
            .write()
            .map_err(lock_error)?
            .snapshots
            .insert(snapshot.session_id.clone(), snapshot.clone());
        Ok(())
    }
    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
        Ok(self
            .state
            .read()
            .map_err(lock_error)?
            .review_receipts
            .get(&(session.clone(), execution.clone()))
            .cloned())
    }
}

impl ReviewPublisher for MemStore {
    fn save_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        let stage = snapshot
            .executions
            .iter()
            .filter(|e| {
                &e.execution_id == execution
                    && e.status == crate::model::ExecutionStatus::Running
                    && e.accepted_output.is_some()
                    && e.pending_route_publication().is_some()
            })
            .collect::<Vec<_>>();
        if stage.len() != 1 {
            return Err(StoreError::InvocationConflict);
        }
        let mut state = self.state.write().map_err(lock_error)?;
        let key = (snapshot.session_id.clone(), execution.clone());
        if state
            .review_stages
            .get(&key)
            .is_some_and(|old| old != stage[0])
        {
            return Err(StoreError::InvocationConflict);
        }
        state.review_stages.insert(key, stage[0].clone());
        state
            .snapshots
            .insert(snapshot.session_id.clone(), snapshot.clone());
        Ok(())
    }
    fn check_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<bool, StoreError> {
        let state = self.state.read().map_err(lock_error)?;
        let Some(stored) = state
            .review_stages
            .get(&(snapshot.session_id.clone(), execution.clone()))
        else {
            return Ok(false);
        };
        let mut matches = snapshot
            .executions
            .iter()
            .filter(|item| &item.execution_id == execution);
        Ok(matches.next() == Some(stored) && matches.next().is_none())
    }
    fn save_published_review(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
        receipt: &AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        if snapshot.status == crate::model::SessionStatus::Cancelled
            || snapshot
                .executions
                .iter()
                .filter(|item| {
                    &item.execution_id == execution
                        && item.status == crate::model::ExecutionStatus::Completed
                })
                .count()
                != 1
        {
            return Err(StoreError::InvalidHistory(
                "invalid published review execution".into(),
            ));
        }
        let mut state = self.state.write().map_err(lock_error)?;
        let key = (snapshot.session_id.clone(), execution.clone());
        if state
            .review_receipts
            .get(&key)
            .is_some_and(|old| old != receipt)
        {
            return Err(StoreError::InvocationConflict);
        }
        state.review_receipts.insert(key, receipt.clone());
        state
            .snapshots
            .insert(snapshot.session_id.clone(), snapshot.clone());
        Ok(())
    }
}
impl SnapshotLoader for MemStore {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        SessionStore::load(self, id)
    }
    fn list_child_snapshots(
        &self,
        parent_id: &SessionId,
    ) -> Result<Vec<SessionSnapshot>, StoreError> {
        let state = self.state.read().map_err(lock_error)?;
        let mut children: Vec<_> = state
            .snapshots
            .values()
            .filter(|s| s.parent_session_id.as_ref() == Some(parent_id))
            .cloned()
            .collect();
        children.sort_by(|a, b| (a.created_at, &a.session_id).cmp(&(b.created_at, &b.session_id)));
        Ok(children)
    }
}
impl NestedInvocationStore for MemStore {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError> {
        let mut state = self.state.write().map_err(lock_error)?;
        reserve_entry(&mut state, request)
    }
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError> {
        Ok(self
            .state
            .read()
            .map_err(lock_error)?
            .invocations
            .get(key)
            .cloned())
    }
    fn list_by_parent(&self, parent: &SessionId) -> Result<Vec<NestedInvocation>, StoreError> {
        Ok(self
            .state
            .read()
            .map_err(lock_error)?
            .invocations
            .values()
            .filter(|e| &e.reservation.parent_session_id == parent)
            .cloned()
            .collect())
    }
    fn ensure_child_allowed(&self, key: &InvocationKey) -> Result<(), StoreError> {
        let state = self.state.read().map_err(lock_error)?;
        let entry = state.invocations.get(key).ok_or(StoreError::NotFound)?;
        if entry.is_fenced() || entry.phase == NestedInvocationPhase::Delivered {
            Err(StoreError::InvocationConflict)
        } else {
            Ok(())
        }
    }
    fn attach(
        &self,
        key: &InvocationKey,
        root: &SessionId,
        role: &str,
        bytes: &[u8],
    ) -> Result<String, StoreError> {
        if !matches!(role, "reservation" | "callee") {
            return Err(StoreError::InvalidId);
        }
        let mut state = self.state.write().map_err(lock_error)?;
        if !state.invocations.contains_key(key) {
            return Err(StoreError::NotFound);
        }
        let hash = digest(bytes);
        let index = (key.clone(), role.to_owned());
        if let Some((old_root, old_hash, old_bytes)) = state.payloads.get(&index) {
            if old_root != root || old_hash != &hash || old_bytes != bytes {
                return Err(StoreError::InvocationConflict);
            }
        } else {
            state
                .payloads
                .insert(index, (root.clone(), hash.clone(), bytes.to_vec()));
        }
        Ok(hash)
    }
    fn hydrate(&self, key: &InvocationKey, role: &str) -> Result<Vec<u8>, StoreError> {
        if !matches!(role, "reservation" | "callee" | "terminal") {
            return Err(StoreError::InvalidId);
        }
        let state = self.state.read().map_err(lock_error)?;
        let (_, hash, bytes) = state
            .payloads
            .get(&(key.clone(), role.to_owned()))
            .ok_or(StoreError::NotFound)?;
        if digest(bytes) != *hash {
            return Err(StoreError::DigestMismatch);
        }
        Ok(bytes.clone())
    }
    fn require_recovery(
        &self,
        key: &InvocationKey,
        reason: &str,
    ) -> Result<NestedInvocation, StoreError> {
        let mut state = self.state.write().map_err(lock_error)?;
        let entry = state.invocations.get_mut(key).ok_or(StoreError::NotFound)?;
        if entry.phase == NestedInvocationPhase::Delivered
            || (entry.phase == NestedInvocationPhase::RecoveryRequired
                && entry.recovery_reason.is_none())
            || entry
                .recovery_reason
                .as_deref()
                .is_some_and(|old| old != reason)
        {
            return Err(StoreError::InvocationConflict);
        }
        entry.phase = NestedInvocationPhase::RecoveryRequired;
        entry.recovery_reason = Some(reason.to_owned());
        Ok(entry.clone())
    }
    fn record_child_terminal(
        &self,
        key: &InvocationKey,
        root: &SessionId,
        bytes: &[u8],
    ) -> Result<NestedInvocation, StoreError> {
        let mut state = self.state.write().map_err(lock_error)?;
        let entry = state.invocations.get(key).ok_or(StoreError::NotFound)?;
        if entry.is_fenced() {
            return Err(StoreError::InvocationConflict);
        }
        let hash = digest(bytes);
        if entry
            .terminal_receipt_digest
            .as_ref()
            .is_some_and(|old| old != &hash)
        {
            return Err(StoreError::InvocationConflict);
        }
        let index = (key.clone(), "terminal".to_owned());
        if let Some((old_root, old_hash, old_bytes)) = state.payloads.get(&index) {
            if old_root != root || old_hash != &hash || old_bytes != bytes {
                return Err(StoreError::InvocationConflict);
            }
        } else if entry.terminal_receipt_digest.is_some()
            || entry.phase == NestedInvocationPhase::Delivered
        {
            return Err(StoreError::InvocationConflict);
        }
        state
            .payloads
            .insert(index, (root.clone(), hash.clone(), bytes.to_vec()));
        let entry = state.invocations.get_mut(key).ok_or(StoreError::NotFound)?;
        entry.terminal_receipt_digest = Some(hash);
        if entry.phase != NestedInvocationPhase::Delivered {
            entry.phase = NestedInvocationPhase::ChildTerminal;
        }
        Ok(entry.clone())
    }
    fn commit_nested_publication(
        &self,
        commit: &NestedPublicationCommit,
    ) -> Result<bool, StoreError> {
        let mut state = self.state.write().map_err(lock_error)?;
        match &commit.update {
            NestedJournalUpdate::Reserve(request) => {
                if request.parent_session_id != commit.parent_snapshot.session_id {
                    return Err(StoreError::InvocationConflict);
                }
                if state
                    .invocations
                    .get(&request.key)
                    .is_some_and(NestedInvocation::is_fenced)
                {
                    return Err(StoreError::InvocationConflict);
                }
                reserve_entry(&mut state, request)?;
                state.snapshots.insert(
                    commit.parent_snapshot.session_id.clone(),
                    commit.parent_snapshot.clone(),
                );
                Ok(true)
            }
            NestedJournalUpdate::Deliver { key, message } => {
                let entry = state.invocations.get(key).ok_or(StoreError::NotFound)?;
                if entry.is_fenced()
                    || entry.reservation.parent_session_id != commit.parent_snapshot.session_id
                    || message.communication_id != key.parent_communication_id()?
                {
                    return Err(StoreError::InvocationConflict);
                }
                let existing = state
                    .snapshots
                    .get(&commit.parent_snapshot.session_id)
                    .and_then(|s| {
                        s.messages
                            .iter()
                            .find(|m| m.communication_id == message.communication_id)
                    });
                if let Some(old) = existing {
                    if old != message {
                        return Err(StoreError::InvocationConflict);
                    }
                    state
                        .invocations
                        .get_mut(key)
                        .ok_or(StoreError::NotFound)?
                        .phase = NestedInvocationPhase::Delivered;
                    return Ok(false);
                }
                if entry.phase == NestedInvocationPhase::Delivered {
                    return Err(StoreError::InvocationConflict);
                }
                let mut snapshot = commit.parent_snapshot.clone();
                if let Some(old) = snapshot
                    .messages
                    .iter()
                    .find(|m| m.communication_id == message.communication_id)
                {
                    if old != message {
                        return Err(StoreError::InvocationConflict);
                    }
                } else {
                    snapshot.messages.push(message.clone());
                }
                state
                    .snapshots
                    .insert(snapshot.session_id.clone(), snapshot);
                state
                    .invocations
                    .get_mut(key)
                    .ok_or(StoreError::NotFound)?
                    .phase = NestedInvocationPhase::Delivered;
                Ok(true)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{ExecutionId, NestedInvocationKind};

    #[test]
    fn legacy_recovery_entry_fences_child_and_delivery() {
        let store = MemStore::new();
        let parent = SessionId::new("parent").unwrap();
        let execution = ExecutionId::new("execution").unwrap();
        let key = InvocationKey::derive(&parent, &execution, "branch");
        let reservation = NestedReservation {
            key: key.clone(),
            parent_session_id: parent,
            source_step_execution_id: execution,
            branch_id: "branch".into(),
            kind: NestedInvocationKind::Fanout,
            child_session_id: SessionId::new("child").unwrap(),
            metadata: serde_json::json!({}),
        };
        let mut json = serde_json::to_value(store.reserve(&reservation).unwrap()).unwrap();
        json["phase"] = serde_json::json!("recoveryRequired");
        let legacy: NestedInvocation = serde_json::from_value(json).unwrap();
        assert!(legacy.is_fenced());
        assert_eq!(
            legacy.effective_recovery_reason(),
            Some("recovery_required: legacy fence without recorded reason")
        );
        store
            .state
            .write()
            .unwrap()
            .invocations
            .insert(key.clone(), legacy);
        assert!(matches!(
            store.ensure_child_allowed(&key),
            Err(StoreError::InvocationConflict)
        ));
        assert!(matches!(
            store.record_child_terminal(&key, &SessionId::new("root").unwrap(), b"receipt"),
            Err(StoreError::InvocationConflict)
        ));
    }
}
