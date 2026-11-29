//! SQLite-backed snapshots and transaction facade.
use crate::{
    journal,
    policy::{SnapshotMeta, TerminalWriteInput, decide_terminal_write},
    tx::Tx,
};
use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::{
    model::{InvocationKey, NestedInvocation, NestedReservation, SessionId, SessionSnapshot},
    store::{
        NestedInvocationStore, NestedPublicationCommit, RuntimeTx, SessionStore, SnapshotLoader,
        StoreError,
    },
};
use rusqlite::{OptionalExtension, params};
use std::sync::Mutex;

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE IF NOT EXISTS workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE IF NOT EXISTS workflow_runtime_payload_refs (root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256));
CREATE TABLE IF NOT EXISTS work_attempts (session_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS work_cancellations (session_id TEXT PRIMARY KEY, pending INTEGER NOT NULL DEFAULT 0, pending_handover INTEGER NOT NULL DEFAULT 0);
";
fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// A store holding a single serialized SQLite connection.
pub struct SqliteStore {
    conn: Mutex<noko_sqlitex::Database>,
}
impl SqliteStore {
    /// Wrap a connection that has passed schema admission and migration.
    #[must_use]
    pub fn from_database(conn: noko_sqlitex::Database) -> Self {
        Self {
            conn: Mutex::new(conn),
        }
    }
    /// Run a closure in a caller-owned deferred transaction.
    pub fn transaction<T>(
        &self,
        f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut conn = self
            .conn
            .lock()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?;
        let transaction = conn.connection_mut().transaction().map_err(backend)?;
        let result = f(&mut Tx::new(&transaction))?;
        transaction.commit().map_err(backend)?;
        Ok(result)
    }
    /// Run a closure in a caller-owned immediate transaction.
    pub fn immediate_transaction<T>(
        &self,
        f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut conn = self
            .conn
            .lock()
            .map_err(|_| StoreError::Backend("store lock poisoned".into()))?;
        let transaction = conn
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(backend)?;
        let result = f(&mut Tx::new(&transaction))?;
        transaction.commit().map_err(backend)?;
        Ok(result)
    }
}
impl SessionStore for SqliteStore {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.transaction(|tx| tx.load_snapshot_tx(id))
    }
    fn save(&self, snap: &SessionSnapshot) -> Result<(), StoreError> {
        self.transaction(|tx| tx.save_snapshot_tx(snap))
    }
}
impl SnapshotLoader for SqliteStore {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        SessionStore::load(self, id)
    }
    fn list_child_snapshots(&self, parent: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError> {
        self.transaction(|tx| {
            let mut stmt = tx
                .connection()
                .prepare(
                    "SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id=?1",
                )
                .map_err(backend)?;
            let ids = stmt
                .query_map([parent.as_str()], |row| row.get::<_, String>(0))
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
        self.transaction(|tx| journal::reserve(tx, request))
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
        self.immediate_transaction(|tx| journal::attach(tx, key, root, role, bytes))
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
        self.immediate_transaction(|tx| journal::require_recovery_with_reason(tx, key, reason))
    }
    fn record_child_terminal(
        &self,
        key: &InvocationKey,
        root: &SessionId,
        bytes: &[u8],
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| journal::record_child_terminal(tx, key, root, bytes))
    }
    fn commit_nested_publication(
        &self,
        commit: &NestedPublicationCommit,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| journal::commit_nested_publication(tx, commit))
    }
}
impl RuntimeTx for Tx<'_> {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError> {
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
pub fn save(tx: &Tx<'_>, snap: &SessionSnapshot) -> Result<(), StoreError> {
    save_with_cancellation_settlement(tx, snap, false)
}

/// Save with an explicit cancellation-settlement operation context.
pub fn save_with_cancellation_settlement(
    tx: &Tx<'_>,
    snap: &SessionSnapshot,
    is_cancellation: bool,
) -> Result<(), StoreError> {
    let conn = tx.connection();
    let has_attempt: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)",
            [snap.session_id.as_str()],
            |r| r.get(0),
        )
        .map_err(backend)?;
    let (pending_cancel, pending_handover): (bool, bool) = conn
        .query_row(
            "SELECT pending,pending_handover FROM work_cancellations WHERE session_id=?1",
            [snap.session_id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(backend)?
        .unwrap_or((false, false));
    let stored = match load(tx, &snap.session_id) {
        Ok(s) => Some(s),
        Err(StoreError::NotFound | StoreError::DigestMismatch) => None,
        Err(e) => return Err(e),
    };
    let stored_meta = match &stored {
        Some(snapshot) => Some(meta(snapshot)),
        None => {
            let header: Option<String> = conn
                .query_row(
                    "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1",
                    [snap.session_id.as_str()],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)?;
            header
                .map(|json| {
                    serde_json::from_str::<SessionSnapshot>(&json)
                        .map(|snapshot| meta(&snapshot))
                        .map_err(backend)
                })
                .transpose()?
        }
    };
    decide_terminal_write(&TerminalWriteInput {
        has_attempt,
        stored: stored_meta,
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
    conn.execute("INSERT INTO workflow_runtime_snapshots VALUES(?1,?2,?3,?4) ON CONFLICT(session_id) DO UPDATE SET root_session_id=excluded.root_session_id,parent_session_id=excluded.parent_session_id,header_json=excluded.header_json", params![snap.session_id.as_str(), snap.root_session_id.as_str(), snap.parent_session_id.as_ref().map(SessionId::as_str), json]).map_err(backend)?;
    let prefix = stored
        .as_ref()
        .filter(|old| {
            old.root_session_id == snap.root_session_id
                && snap.executions.starts_with(&old.executions)
        })
        .map_or(0, |old| old.executions.len());
    if prefix == 0 {
        conn.execute(
            "DELETE FROM workflow_runtime_executions WHERE session_id=?1",
            [snap.session_id.as_str()],
        )
        .map_err(backend)?;
    }
    for (ordinal, execution) in snap.executions.iter().enumerate().skip(prefix) {
        let value = serde_json::to_value(execution).map_err(backend)?;
        let bytes = canonical_json(&value).map_err(backend)?;
        let digest = sha256_hex(&bytes);
        conn.execute(
            "INSERT OR IGNORE INTO workflow_runtime_payloads VALUES(?1,?2,?3)",
            params![snap.root_session_id.as_str(), digest, bytes],
        )
        .map_err(backend)?;
        conn.execute(
            "INSERT INTO workflow_runtime_executions VALUES(?1,?2,?3,?4)",
            params![
                snap.session_id.as_str(),
                ordinal as i64,
                snap.root_session_id.as_str(),
                digest
            ],
        )
        .map_err(backend)?;
    }
    crate::payload::release_root(tx, snap.root_session_id.as_str())?;
    Ok(())
}
/// Load and verify a snapshot's ordered execution payloads.
pub fn load(tx: &Tx<'_>, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
    let conn = tx.connection();
    let json: String = conn
        .query_row(
            "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1",
            [id.as_str()],
            |r| r.get(0),
        )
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
    let mut stmt = conn.prepare("SELECT e.ordinal,e.payload_sha256,p.payload FROM workflow_runtime_executions e LEFT JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1 ORDER BY e.ordinal").map_err(backend)?;
    let mut rows = stmt.query([id.as_str()]).map_err(backend)?;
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
