//! SQLite-backed snapshots and transaction facade.
pub(crate) mod admission;
mod budget;
mod continuation;
mod rerun;
mod rerun_commit;
mod review_stage;
use crate::error::backend;
use crate::{
    journal,
    policy::{SnapshotMeta, TerminalWriteInput, decide_terminal_write},
    tx::Tx,
};
pub use continuation::ContinuationAppend;
use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::{
    model::{
        AcceptedReviewReceipt, ExecutionId, ExecutionStatus, InvocationKey, NestedInvocation,
        NestedReservation, SessionId, SessionSnapshot,
    },
    store::{
        NestedInvocationStore, NestedPublicationCommit, RerunCommit, RerunStore, RuntimeTx,
        SessionStore, SnapshotLoader, StoreError,
    },
};
use noko_sqlitex::turso::{OptionalExtension, params};
use serde_json::Value;
use std::sync::Mutex;

/// A snapshot with its optional persisted owner and admission data.
pub type PersistedSessionRecord = (SessionSnapshot, Option<String>, Option<Value>);

// `workflow_work_cancellation_delete` deliberately leaves `work_attempts` alone.
// Attempt rows are budget evidence: noko-work's terminal guard fails closed when a
// prior attempt has no snapshot, and deleting the row would also cascade through
// noko-work's foreign keys. `payload::delete_family` removes them explicitly.
pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS workflow_runtime_snapshots_by_parent ON workflow_runtime_snapshots(parent_session_id);
CREATE INDEX IF NOT EXISTS workflow_runtime_snapshots_by_root ON workflow_runtime_snapshots(root_session_id);
CREATE TABLE IF NOT EXISTS workflow_serve_admissions (session_id TEXT PRIMARY KEY NOT NULL);
CREATE TRIGGER IF NOT EXISTS workflow_serve_admissions_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_serve_admissions WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_monitor_authority (
    session_id TEXT PRIMARY KEY NOT NULL,
    epoch INTEGER NOT NULL CHECK(epoch >= 0),
    active INTEGER NOT NULL CHECK(active IN (0, 1)),
    intervention_count INTEGER NOT NULL CHECK(intervention_count >= 0),
    restart_count INTEGER NOT NULL CHECK(restart_count >= 0)
);
CREATE TRIGGER IF NOT EXISTS workflow_monitor_authority_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_monitor_authority WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_monitor_drains (session_id TEXT PRIMARY KEY, epoch INTEGER NOT NULL, snapshot_header TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_monitor_restarts (session_id TEXT NOT NULL, epoch INTEGER NOT NULL, successor_id TEXT NOT NULL UNIQUE, PRIMARY KEY(session_id,epoch));
CREATE TABLE IF NOT EXISTS workflow_monitor_escalations (
    session_id TEXT PRIMARY KEY NOT NULL,
    epoch INTEGER NOT NULL,
    escalation_count INTEGER NOT NULL CHECK(escalation_count > 0),
    reason TEXT NOT NULL,
    snapshot_header TEXT NOT NULL
);
CREATE TRIGGER IF NOT EXISTS workflow_monitor_escalations_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_monitor_escalations WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE INDEX IF NOT EXISTS workflow_runtime_executions_by_payload ON workflow_runtime_executions(root_session_id, payload_sha256);
CREATE TABLE IF NOT EXISTS workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE IF NOT EXISTS workflow_runtime_payload_refs (root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256));
CREATE INDEX IF NOT EXISTS workflow_runtime_payload_refs_by_child ON workflow_runtime_payload_refs(root_session_id, child_sha256);
CREATE TABLE IF NOT EXISTS workflow_execution_owners (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow_name TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_execution_admissions (
    session_id TEXT PRIMARY KEY NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE,
    version INTEGER NOT NULL CHECK(version = 1),
    admission_json BLOB NOT NULL CHECK(typeof(admission_json) = 'blob' AND length(admission_json) BETWEEN 2 AND 8388608)
);
CREATE TRIGGER IF NOT EXISTS workflow_execution_admission_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_admissions WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_attempt_proofs (
    session_id TEXT NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE,
    attempt_id TEXT NOT NULL,
    owner TEXT NOT NULL,
    settled INTEGER NOT NULL DEFAULT 0 CHECK(settled IN (0, 1)),
    PRIMARY KEY(session_id, attempt_id)
);
CREATE TABLE IF NOT EXISTS workflow_execution_routes (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, identity TEXT, PRIMARY KEY(session_id, execution_id));
CREATE TRIGGER IF NOT EXISTS workflow_execution_route_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_routes WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS workflow_claim_protocol (session_id TEXT PRIMARY KEY, version INTEGER NOT NULL CHECK(version=1));
CREATE TABLE IF NOT EXISTS workflow_session_claims (session_id TEXT NOT NULL, generation TEXT NOT NULL, owner TEXT NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('reserved','active','released')), execution_id TEXT, PRIMARY KEY(session_id,generation));
CREATE UNIQUE INDEX IF NOT EXISTS workflow_one_live_claim ON workflow_session_claims(session_id) WHERE phase != 'released';
CREATE TRIGGER IF NOT EXISTS workflow_claim_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_session_claims WHERE session_id=OLD.session_id; DELETE FROM workflow_claim_protocol WHERE session_id=OLD.session_id; END;
CREATE UNIQUE INDEX IF NOT EXISTS workflow_attempt_one_unsettled ON workflow_attempt_proofs(session_id) WHERE settled = 0;
CREATE TABLE IF NOT EXISTS workflow_review_receipts (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, receipt_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TABLE IF NOT EXISTS workflow_review_stages (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, execution_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TRIGGER IF NOT EXISTS workflow_execution_owner_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_owners WHERE session_id=OLD.session_id; END;
CREATE TRIGGER IF NOT EXISTS workflow_review_receipt_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_review_receipts WHERE session_id=OLD.session_id; END;
CREATE TRIGGER IF NOT EXISTS workflow_review_stage_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_review_stages WHERE session_id=OLD.session_id; END;
CREATE TABLE IF NOT EXISTS work_attempts (session_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS work_cancellations (session_id TEXT PRIMARY KEY, pending INTEGER NOT NULL DEFAULT 0, pending_handover INTEGER NOT NULL DEFAULT 0);
CREATE TRIGGER IF NOT EXISTS workflow_work_cancellation_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM work_cancellations WHERE session_id=OLD.session_id; END;
";
/// A borrowed, authenticated review write bound to the original snapshot.
pub enum ReviewPublication<'a> {
    /// Stage a checked pending review.
    Stage {
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
    },
    /// Publish the checked receipt.
    Receipt {
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        receipt: &'a AcceptedReviewReceipt,
    },
}
impl<'a> ReviewPublication<'a> {
    fn parts(
        &self,
    ) -> (
        &'a SessionSnapshot,
        &'a ExecutionId,
        Option<&'a AcceptedReviewReceipt>,
    ) {
        match self {
            Self::Stage {
                snapshot,
                execution,
            } => (snapshot, execution, None),
            Self::Receipt {
                snapshot,
                execution,
                receipt,
            } => (snapshot, execution, Some(receipt)),
        }
    }
}

/// An owner-authorized session and the immutable record written at admission.
pub struct OwnedSnapshotWithAdmission {
    pub workflow_name: String,
    pub snapshot: SessionSnapshot,
    /// Older sessions have no separate admission record.
    pub admission: Option<Value>,
}

/// A store holding a single serialized SQLite connection.
pub struct SqliteStore {
    conn: Mutex<noko_sqlitex::turso::Database>,
}
impl SqliteStore {
    /// Atomically save a snapshot and its explicit review publication.
    pub fn save_review_publication(
        &self,
        snapshot: &SessionSnapshot,
        publication: &ReviewPublication<'_>,
    ) -> Result<(), StoreError> {
        self.transaction(|tx| {
            crate::local_fanout_admission::reject_generic_claim(tx, &snapshot.session_id)?;
            save_with_review_publication(tx, snapshot, false, Some(publication))
        })
    }
    /// Wrap a connection that has passed schema admission and migration.
    #[must_use]
    pub fn from_database(conn: noko_sqlitex::turso::Database) -> Self {
        Self {
            conn: Mutex::new(conn),
        }
    }
    /// Run a closure in a caller-owned deferred transaction.
    pub fn transaction<T>(
        &self,
        f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.run(noko_sqlitex::turso::TransactionBehavior::Deferred, f)
    }
    /// Run a closure in a caller-owned immediate transaction.
    pub fn immediate_transaction<T>(
        &self,
        f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.run(noko_sqlitex::turso::TransactionBehavior::Immediate, f)
    }
    /// Begin a transaction whose schema is current before the closure runs.
    ///
    /// Turso fails a statement closed with `SchemaChanged` when another
    /// process changed the schema after this connection cached it. The closure
    /// is `FnOnce`, so the schema is probed right after `BEGIN`: on a stale
    /// schema the empty transaction is rolled back, the schema is reparsed in
    /// autocommit, and `BEGIN` is retried (bounded). The probe also pins the
    /// read snapshot, so the closure never observes a later schema change.
    fn run<T>(
        &self,
        behavior: noko_sqlitex::turso::TransactionBehavior,
        f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        const PROBE: &str = "SELECT count(*) FROM sqlite_schema";
        let mut conn = self
            .conn
            .lock()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?;
        let mut retries = 0;
        loop {
            let transaction = conn
                .connection_mut()
                .transaction_with_behavior(behavior)
                .map_err(backend)?;
            match transaction
                .connection()
                .query_row(PROBE, (), |row| row.get::<_, i64>(0))
            {
                Ok(_) => {
                    let result = f(&mut Tx::new(&transaction))?;
                    transaction.commit().map_err(backend)?;
                    return Ok(result);
                }
                Err(error) if error.is_schema_changed() && retries < 3 => {
                    retries += 1;
                    drop(transaction);
                    // Autocommit statements reparse a stale schema and retry.
                    conn.connection()
                        .query_row(PROBE, (), |row| row.get::<_, i64>(0))
                        .map_err(backend)?;
                }
                Err(error) => return Err(backend(error)),
            }
        }
    }
}
/// Create a session and admission record in the caller's transaction.
pub fn create_owned_with_admission_in(
    tx: &Tx<'_>,
    snapshot: &SessionSnapshot,
    owner: &str,
    workflow_name: &str,
    admission: &Value,
) -> Result<(), StoreError> {
    let bytes = admission::encode(admission)?;
    create_owned(tx, snapshot, owner, workflow_name)?;
    admission::insert(tx, &snapshot.session_id, &bytes)
}

impl SqliteStore {
    /// Atomically create a snapshot and its host-authenticated ownership binding.
    /// The caller must supply identity and workflow name from trusted admission,
    /// never from GraphQL arguments. Existing sessions cannot be claimed.
    pub fn create_owned_snapshot(
        &self,
        snapshot: &SessionSnapshot,
        owner: &str,
        workflow_name: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| create_owned(tx, snapshot, owner, workflow_name))
    }

    /// Atomically create an owned snapshot and its immutable admission record.
    ///
    /// The caller supplies admission data from host validation, outside mutable
    /// snapshot metadata. Sessions created with the legacy method have no record.
    pub fn create_owned_snapshot_with_admission(
        &self,
        snapshot: &SessionSnapshot,
        owner: &str,
        workflow_name: &str,
        admission: &Value,
    ) -> Result<(), StoreError> {
        let bytes = admission::encode(admission)?;
        self.immediate_transaction(|tx| {
            create_owned(tx, snapshot, owner, workflow_name)?;
            admission::insert(tx, &snapshot.session_id, &bytes)
        })
    }

    /// Load ownership, snapshot, and admission data in the same read transaction.
    pub fn load_owned_snapshot_with_admission(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Option<OwnedSnapshotWithAdmission>, StoreError> {
        self.transaction(|tx| {
            load_owned(tx, id, owner)?
                .map(|(workflow_name, snapshot)| {
                    Ok(OwnedSnapshotWithAdmission {
                        workflow_name,
                        snapshot,
                        admission: admission::read(tx, id)?,
                    })
                })
                .transpose()
        })
    }

    /// Load a snapshot and its persisted owner and admission in one transaction.
    pub fn load_snapshot_with_persisted_owner_and_admission(
        &self,
        id: &SessionId,
    ) -> Result<Option<PersistedSessionRecord>, StoreError> {
        self.transaction(|tx| {
            let snapshot = match load(tx, id) {
                Ok(snapshot) => snapshot,
                Err(StoreError::NotFound) => return Ok(None),
                Err(error) => return Err(error),
            };
            let owner = tx
                .connection()
                .query_row(
                    "SELECT owner FROM workflow_execution_owners WHERE session_id=?1",
                    params![id.as_str()],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)?;
            Ok(Some((snapshot, owner, admission::read(tx, id)?)))
        })
    }

    /// Load a snapshot only when its persisted binding exactly matches the owner.
    pub fn load_owned_snapshot(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Option<(String, SessionSnapshot)>, StoreError> {
        self.transaction(|tx| load_owned(tx, id, owner))
    }

    /// Load an owned snapshot without waiting for this store's connection lock.
    pub fn try_load_owned_snapshot(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Option<(String, SessionSnapshot)>, StoreError> {
        let mut conn = self
            .conn
            .try_lock()
            .map_err(|_| StoreError::Backend("store connection unavailable".into()))?;
        let transaction = conn.connection_mut().transaction().map_err(backend)?;
        let result = load_owned(&Tx::new(&transaction), id, owner)?;
        transaction.commit().map_err(backend)?;
        Ok(result)
    }
}

pub(crate) fn create_owned(
    tx: &Tx<'_>,
    snapshot: &SessionSnapshot,
    owner: &str,
    workflow_name: &str,
) -> Result<(), StoreError> {
    if owner.is_empty() || workflow_name.is_empty() {
        return Err(StoreError::InvalidId);
    }
    let exists: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?1)
                 OR EXISTS(SELECT 1 FROM workflow_execution_owners WHERE session_id=?1)
                 OR EXISTS(SELECT 1 FROM workflow_execution_admissions WHERE session_id=?1)",
            params![snapshot.session_id.as_str()],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    if exists {
        return Err(StoreError::InvocationConflict);
    }
    save(tx, snapshot)?;
    tx.connection()
        .execute(
            "INSERT INTO workflow_execution_owners(session_id,owner,workflow_name) VALUES(?1,?2,?3)",
            params![snapshot.session_id.as_str(), owner, workflow_name],
        )
        .map_err(backend)?;
    Ok(())
}

pub(crate) fn load_owned(
    tx: &Tx<'_>,
    id: &SessionId,
    owner: &str,
) -> Result<Option<(String, SessionSnapshot)>, StoreError> {
    let name: Option<String> = tx
        .connection()
        .query_row(
            "SELECT workflow_name FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2",
            params![id.as_str(), owner],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?;
    name.map(|name| load(tx, id).map(|snapshot| (name, snapshot)))
        .transpose()
}

impl SessionStore for SqliteStore {
    fn is_fanout_child(&self, snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        let Some(parent) = &snapshot.parent_session_id else {
            return Ok(false);
        };
        self.transaction(|tx| {
            Ok(crate::journal::list_by_parent(tx, parent)?
                .iter()
                .any(|entry| {
                    entry.reservation.child_session_id == snapshot.session_id
                        && entry.reservation.kind == noko_session::NestedInvocationKind::Fanout
                }))
        })
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.transaction(|tx| tx.load_snapshot_tx(id))
    }
    fn save(&self, snap: &SessionSnapshot) -> Result<(), StoreError> {
        self.transaction(|tx| tx.save_snapshot_tx(snap))
    }
    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
        self.transaction(|tx| read_review_receipt(tx, session, execution))
    }
}
impl noko_session::ReviewPublisher for SqliteStore {
    fn save_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.save_review_publication(
            snapshot,
            &ReviewPublication::Stage {
                snapshot,
                execution,
            },
        )
    }
    fn check_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<bool, StoreError> {
        let matches: Vec<_> = snapshot
            .executions
            .iter()
            .filter(|item| &item.execution_id == execution)
            .collect();
        if matches.len() != 1 {
            return Ok(false);
        }
        let expected = review_stage::encode(matches[0]).map_err(backend)?;
        self.transaction(|tx| {
            let actual: Option<String> = tx.connection().query_row("SELECT execution_json FROM workflow_review_stages WHERE session_id=?1 AND execution_id=?2", params![snapshot.session_id.as_str(), execution.as_str()], |row| row.get(0)).optional().map_err(backend)?;
            Ok(actual.as_deref().is_some_and(|actual| review_stage::matches(actual, &expected)))
        })
    }
    fn save_published_review(
        &self,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
        receipt: &AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        self.save_review_publication(
            snapshot,
            &ReviewPublication::Receipt {
                snapshot,
                execution,
                receipt,
            },
        )
    }
}
fn read_review_receipt(
    tx: &Tx<'_>,
    session: &SessionId,
    execution: &ExecutionId,
) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
    let table_exists: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='workflow_review_receipts')",
        [], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !table_exists {
        return Ok(None);
    }
    let json: Option<String> = tx.connection().query_row("SELECT receipt_json FROM workflow_review_receipts WHERE session_id=?1 AND execution_id=?2", params![session.as_str(), execution.as_str()], |row| row.get(0)).optional().map_err(backend)?;
    json.map(|value| serde_json::from_str(&value).map_err(backend))
        .transpose()
}
impl SnapshotLoader for SqliteStore {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        SessionStore::load(self, id)
    }
    fn list_child_snapshots(&self, parent: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError> {
        self.transaction(|tx| {
            let mut stmt = tx
                .connection()
                .prepare_cached(
                    "SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id=?1",
                )
                .map_err(backend)?;
            let ids = stmt
                .query_map(params![parent.as_str()], |row| row.get::<_, String>(0))
                .map_err(backend)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(backend)?;
            let mut children = ids
                .into_iter()
                .map(|id| {
                    let id = SessionId::new(&id).map_err(|_| StoreError::InvalidId)?;
                    load(tx, &id)
                })
                .collect::<Result<Vec<_>, StoreError>>()?;
            children
                .sort_by(|a, b| (a.created_at, &a.session_id).cmp(&(b.created_at, &b.session_id)));
            Ok(children)
        })
    }
}
impl NestedInvocationStore for SqliteStore {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            crate::local_fanout::reject_generic(tx, &request.key)?;
            journal::reserve(tx, request)
        })
    }
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError> {
        self.transaction(|tx| journal::load(tx, key))
    }
    fn list_by_parent(&self, parent: &SessionId) -> Result<Vec<NestedInvocation>, StoreError> {
        self.immediate_transaction(|tx| journal::list_by_parent(tx, parent))
    }
    fn ensure_child_allowed(&self, key: &InvocationKey) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| journal::ensure_child_allowed(tx, key))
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
        self.immediate_transaction(|tx| {
            crate::local_fanout::reject_generic(tx, key)?;
            journal::attach(tx, key, root, role, bytes)
        })
    }
    fn hydrate(&self, key: &InvocationKey, role: &str) -> Result<Vec<u8>, StoreError> {
        if !matches!(role, "reservation" | "callee" | "terminal") {
            return Err(StoreError::InvalidId);
        }
        self.immediate_transaction(|tx| journal::hydrate(tx, key, role))
    }
    fn require_recovery(
        &self,
        key: &InvocationKey,
        reason: &str,
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            crate::local_fanout::reject_generic(tx, key)?;
            journal::require_recovery_with_reason(tx, key, reason)
        })
    }
    fn record_child_terminal(
        &self,
        key: &InvocationKey,
        root: &SessionId,
        bytes: &[u8],
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            crate::local_fanout::reject_generic(tx, key)?;
            journal::record_child_terminal(tx, key, root, bytes)
        })
    }
    fn commit_nested_publication(
        &self,
        commit: &NestedPublicationCommit,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            let key = match &commit.update {
                noko_session::NestedJournalUpdate::Reserve(reservation) => &reservation.key,
                noko_session::NestedJournalUpdate::Deliver { key, .. } => key,
            };
            crate::local_fanout::reject_generic(tx, key)?;
            journal::commit_nested_publication(tx, commit)
        })
    }
}
impl RuntimeTx for Tx<'_> {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError> {
        crate::local_fanout_admission::reject_generic_claim(self, &snap.session_id)?;
        save(self, snap)
    }
    fn load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        load(self, id)
    }
    fn delete_family_tx(&mut self, ids: &[SessionId]) -> Result<u64, StoreError> {
        crate::payload::delete_family(self, ids)
    }
}
fn meta(snap: &SessionSnapshot) -> SnapshotMeta {
    SnapshotMeta {
        status: snap.status,
        failure_kind: snap.failure_kind.clone(),
        updated_at: snap.updated_at,
    }
}
/// Persist snapshot and execution rows atomically in an existing caller transaction.
/// Create a snapshot only if its session does not already exist. The caller must
/// hold an immediate transaction across authorization and this operation.
pub fn create_new(tx: &Tx<'_>, snap: &SessionSnapshot) -> Result<(), StoreError> {
    match load(tx, &snap.session_id) {
        Err(StoreError::NotFound) => save(tx, snap),
        Ok(_) => Err(StoreError::InvocationConflict),
        Err(error) => Err(error),
    }
}

pub fn save(tx: &Tx<'_>, snap: &SessionSnapshot) -> Result<(), StoreError> {
    save_with_cancellation_settlement(tx, snap, false)
}

/// Save with an explicit cancellation-settlement operation context.
pub fn save_with_cancellation_settlement(
    tx: &Tx<'_>,
    snap: &SessionSnapshot,
    is_cancellation: bool,
) -> Result<(), StoreError> {
    save_with_review_publication(tx, snap, is_cancellation, None)
}

/// Save with an explicit borrowed review publication in the caller's transaction.
pub fn save_with_review_publication(
    tx: &Tx<'_>,
    snap: &SessionSnapshot,
    is_cancellation: bool,
    publication: Option<&ReviewPublication<'_>>,
) -> Result<(), StoreError> {
    crate::local_fanout_admission::reject_generic_claim(tx, &snap.session_id)?;
    save_claimed_authorized(tx, snap, is_cancellation, publication)
}

pub(crate) fn save_claimed_authorized(
    tx: &Tx<'_>,
    snap: &SessionSnapshot,
    is_cancellation: bool,
    publication: Option<&ReviewPublication<'_>>,
) -> Result<(), StoreError> {
    save_claimed_authorized_with_stored(tx, snap, None, is_cancellation, publication)
}

/// [`save_claimed_authorized`] for a caller that already holds the verified stored
/// snapshot of `snap.session_id` in this transaction and has written nothing to that
/// session since reading it. `known_stored` of `None` loads it here.
pub(crate) fn save_claimed_authorized_with_stored(
    tx: &Tx<'_>,
    snap: &SessionSnapshot,
    known_stored: Option<&SessionSnapshot>,
    is_cancellation: bool,
    publication: Option<&ReviewPublication<'_>>,
) -> Result<(), StoreError> {
    if let Some(publication) = publication {
        let (original, execution, receipt) = publication.parts();
        if original.status == noko_session::SessionStatus::Cancelled
            || original
                .executions
                .iter()
                .filter(|item| {
                    &item.execution_id == execution
                        && if receipt.is_some() {
                            item.status == ExecutionStatus::Completed
                        } else {
                            item.status == ExecutionStatus::Running
                                && item.accepted_output.is_some()
                                && item.pending_route_publication().is_some()
                        }
                })
                .count()
                != 1
        {
            return Err(StoreError::InvalidHistory(
                "invalid published review execution".into(),
            ));
        }
        if original != snap {
            let mut cancelled = original.clone();
            cancelled.status = noko_session::SessionStatus::Cancelled;
            cancelled.failure_kind = Some(noko_session::FailureKind::Cancelled);
            if !is_cancellation || !original.status.is_terminal() || cancelled != *snap {
                return Err(StoreError::InvocationConflict);
            }
        }
    }
    let conn = tx.connection();
    let has_attempt: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)",
            params![snap.session_id.as_str()],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    let (pending_cancel, pending_handover): (bool, bool) = conn
        .query_row(
            "SELECT pending,pending_handover FROM work_cancellations WHERE session_id=?1",
            params![snap.session_id.as_str()],
            |r| {
                Ok((
                    r.get::<_, i64>(0).map(|v| v != 0)?,
                    r.get::<_, i64>(1).map(|v| v != 0)?,
                ))
            },
        )
        .optional()
        .map_err(backend)?
        .unwrap_or((false, false));
    // Only an absent session may be written fresh. A stored session that fails
    // verification is evidence of corruption and must never be overwritten.
    let loaded;
    let stored: Option<&SessionSnapshot> = match known_stored {
        Some(known) => {
            debug_assert_eq!(known.session_id, snap.session_id);
            Some(known)
        }
        None => {
            loaded = match load(tx, &snap.session_id) {
                Ok(s) => Some(s),
                Err(StoreError::NotFound) => None,
                Err(e) => return Err(e),
            };
            loaded.as_ref()
        }
    };
    decide_terminal_write(&TerminalWriteInput {
        has_attempt,
        stored: stored.map(meta),
        incoming: meta(snap),
        pending_cancel,
        pending_handover,
        is_cancellation,
    })?;
    let mut header = serde_json::to_value(snap).map_err(backend)?;
    let witness = sha256_hex(&canonical_json(&header["executions"]).map_err(backend)?);
    let object = header
        .as_object_mut()
        .ok_or_else(|| StoreError::Backend("invalid snapshot".into()))?;
    object.insert("executions".into(), serde_json::json!([]));
    object.insert("_rielaExecutionStorage".into(), serde_json::json!("rows"));
    object.insert("_rielaExecutionWitness".into(), serde_json::json!(witness));
    object.insert(
        "_rielaExecutionCount".into(),
        serde_json::json!(snap.executions.len()),
    );
    let json = serde_json::to_string(&header).map_err(backend)?;
    conn.prepare_cached("INSERT INTO workflow_runtime_snapshots VALUES(?1,?2,?3,?4) ON CONFLICT(session_id) DO UPDATE SET root_session_id=excluded.root_session_id,parent_session_id=excluded.parent_session_id,header_json=excluded.header_json").map_err(backend)?.execute(params![snap.session_id.as_str(), snap.root_session_id.as_str(), snap.parent_session_id.as_ref().map(SessionId::as_str), json]).map_err(backend)?;
    if snap.status.is_terminal() {
        conn.execute("UPDATE workflow_inbound_receipt_state SET terminal_at=COALESCE(terminal_at, unixepoch()), outcome=CASE WHEN outcome='pending' THEN 'no_effect' ELSE outcome END WHERE session_id=?1", params![snap.session_id.as_str()]).map_err(backend)?;
        if snap.status != noko_session::SessionStatus::Completed {
            // A root that ended without completing leaves no consumer for a callee's
            // committed handover request: retire it in this same settlement.
            let has_table: bool = conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_handover_requests')",
                    [],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(backend)?;
            if has_table {
                conn.execute("UPDATE work_handover_requests SET consumed=1,payload_json=json_set(payload_json,'$.cancelled',json('true')) WHERE session_id=?1 AND consumed=0", params![snap.session_id.as_str()]).map_err(backend)?;
            }
        }
    }
    // Write only the ordinals that differ. A verified stored snapshot owns
    // exactly ordinals 0..len; without one, orphan rows may still exist.
    match stored {
        None => {
            conn.execute(
                "DELETE FROM workflow_runtime_executions WHERE session_id=?1",
                params![snap.session_id.as_str()],
            )
            .map_err(backend)?;
        }
        Some(old) if old.executions.len() > snap.executions.len() => {
            conn.execute(
                "DELETE FROM workflow_runtime_executions WHERE session_id=?1 AND ordinal>=?2",
                params![snap.session_id.as_str(), snap.executions.len() as i64],
            )
            .map_err(backend)?;
        }
        Some(_) => {}
    }
    // A changed root moves every row to a different payload namespace.
    let reusable = stored
        .filter(|old| old.root_session_id == snap.root_session_id)
        .map_or(&[][..], |old| old.executions.as_slice());
    for (ordinal, execution) in snap.executions.iter().enumerate() {
        if reusable.get(ordinal) == Some(execution) {
            continue;
        }
        let value = serde_json::to_value(execution).map_err(backend)?;
        let bytes = canonical_json(&value).map_err(backend)?;
        let digest = sha256_hex(&bytes);
        conn.prepare_cached("INSERT OR IGNORE INTO workflow_runtime_payloads VALUES(?1,?2,?3)")
            .map_err(backend)?
            .execute(params![snap.root_session_id.as_str(), digest, bytes])
            .map_err(backend)?;
        conn.prepare_cached(
            "INSERT INTO workflow_runtime_executions VALUES(?1,?2,?3,?4) ON CONFLICT(session_id,ordinal) DO UPDATE SET root_session_id=excluded.root_session_id,payload_sha256=excluded.payload_sha256",
        )
        .map_err(backend)?
        .execute(params![
                snap.session_id.as_str(),
                ordinal as i64,
                snap.root_session_id.as_str(),
                digest
            ])
            .map_err(backend)?;
    }
    crate::payload::release_root(tx, snap.root_session_id.as_str())?;
    if let Some(publication) = publication {
        let (original, execution, receipt) = publication.parts();
        if original != snap {
            return Ok(());
        }
        if receipt.is_none() {
            let stage = snap
                .executions
                .iter()
                .find(|e| e.execution_id == *execution)
                .ok_or(StoreError::InvocationConflict)?;
            let json = review_stage::encode(stage).map_err(backend)?;
            conn.execute("INSERT INTO workflow_review_stages VALUES(?1,?2,?3) ON CONFLICT(session_id,execution_id) DO UPDATE SET execution_json=excluded.execution_json WHERE execution_json=excluded.execution_json", params![snap.session_id.as_str(), execution.as_str(), json]).map_err(backend)?;
            let existing: String = conn.query_row("SELECT execution_json FROM workflow_review_stages WHERE session_id=?1 AND execution_id=?2", params![snap.session_id.as_str(), execution.as_str()], |row| row.get(0)).map_err(backend)?;
            if !review_stage::matches(&existing, &json) {
                return Err(StoreError::InvocationConflict);
            }
            return Ok(());
        }
        let receipt = receipt.ok_or(StoreError::InvocationConflict)?;
        let json = serde_json::to_string(receipt).map_err(backend)?;
        let existing = read_review_receipt(tx, &snap.session_id, execution)?;
        if existing.as_ref().is_some_and(|old| old != receipt) {
            return Err(StoreError::InvocationConflict);
        }
        conn.execute(
            "INSERT OR IGNORE INTO workflow_review_receipts VALUES(?1,?2,?3)",
            params![snap.session_id.as_str(), execution.as_str(), json],
        )
        .map_err(backend)?;
    }
    Ok(())
}
/// Load and verify a snapshot's ordered execution payloads.
pub fn load(tx: &Tx<'_>, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
    let conn = tx.connection();
    let json: String = conn
        .prepare_cached("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1")
        .map_err(backend)?
        .query_row(params![id.as_str()], |r| r.get(0))
        .optional()
        .map_err(backend)?
        .ok_or(StoreError::NotFound)?;
    let mut header: serde_json::Value = serde_json::from_str(&json).map_err(backend)?;
    let expected_count = header
        .get("_rielaExecutionCount")
        .and_then(serde_json::Value::as_u64)
        .ok_or(StoreError::DigestMismatch)?;
    let expected_digest = header
        .get("_rielaExecutionWitness")
        .and_then(serde_json::Value::as_str)
        .ok_or(StoreError::DigestMismatch)?
        .to_owned();
    let mut stmt = conn.prepare_cached("SELECT e.ordinal,e.payload_sha256,p.payload FROM workflow_runtime_executions e LEFT JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1 ORDER BY e.ordinal").map_err(backend)?;
    let mut rows = stmt.query(params![id.as_str()]).map_err(backend)?;
    let mut values = Vec::new();
    while let Some(row) = rows.next().map_err(backend)? {
        let ordinal: i64 = row.get(0).map_err(backend)?;
        if ordinal != values.len() as i64 {
            return Err(StoreError::DigestMismatch);
        }
        let digest: String = row.get(1).map_err(backend)?;
        let bytes: Vec<u8> = row.get(2).map_err(|_| StoreError::DigestMismatch)?;
        if sha256_hex(&bytes) != digest {
            return Err(StoreError::DigestMismatch);
        }
        values.push(serde_json::from_slice::<serde_json::Value>(&bytes).map_err(backend)?);
    }
    let executions = serde_json::Value::Array(values);
    if executions.as_array().map_or(0, Vec::len) as u64 != expected_count
        || sha256_hex(&canonical_json(&executions).map_err(backend)?) != expected_digest
    {
        return Err(StoreError::DigestMismatch);
    }
    header["executions"] = executions;
    serde_json::from_value(header).map_err(backend)
}

#[cfg(test)]
mod persisted_owner_tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    fn snapshot(id: &str) -> SessionSnapshot {
        serde_json::from_value(json!({
            "sessionId": id, "rootSessionId": id, "workflowId": "workflow",
            "status": "running", "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z", "executions": [], "messages": [],
            "variables": null, "metadata": null,
        }))
        .unwrap()
    }

    #[test]
    fn host_loader_returns_each_owner_and_admission_and_handles_legacy() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = SqliteStore::from_database(
            crate::schema::open(&root.path().canonicalize().unwrap()).unwrap(),
        );
        let a = snapshot("a");
        let b = snapshot("b");
        let legacy = snapshot("legacy");
        store
            .create_owned_snapshot_with_admission(&a, "owner-a", "workflow", &json!({"key":"a"}))
            .unwrap();
        store
            .create_owned_snapshot_with_admission(&b, "owner-b", "workflow", &json!({"key":"b"}))
            .unwrap();
        store.save(&legacy).unwrap();
        for (snap, owner, admission) in [
            (&a, Some("owner-a"), Some(json!({"key":"a"}))),
            (&b, Some("owner-b"), Some(json!({"key":"b"}))),
            (&legacy, None, None),
        ] {
            let (loaded, actual_owner, actual_admission) = store
                .load_snapshot_with_persisted_owner_and_admission(&snap.session_id)
                .unwrap()
                .unwrap();
            assert_eq!(loaded, *snap);
            assert_eq!(actual_owner.as_deref(), owner);
            assert_eq!(actual_admission, admission);
        }
        assert!(
            store
                .load_owned_snapshot(&a.session_id, "owner-b")
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .load_snapshot_with_persisted_owner_and_admission(
                    &SessionId::new("missing").unwrap()
                )
                .unwrap()
                .is_none()
        );
    }
}
