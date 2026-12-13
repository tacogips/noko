//! Lookup helpers for takeover defaults and expired owner reconciliation.

use noko_clock::InstantUtc;
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, Tx};

use super::{HandoverErrorCode, HandoverRuntimeBinding};

pub(super) fn latest_handover_id(
    tx: &Tx<'_>,
    task_id: &str,
) -> Result<Option<String>, HandoverErrorCode> {
    let mut statement = tx.connection().prepare(
        "SELECT id FROM work_handovers WHERE task_id=?1 ORDER BY json_extract(payload_json,'$.createdAt') DESC, id DESC LIMIT 1",
    ).map_err(|_| HandoverErrorCode::Internal)?;
    let mut rows = statement
        .query(params![task_id])
        .map_err(|_| HandoverErrorCode::Internal)?;
    rows.next()
        .map_err(|_| HandoverErrorCode::Internal)?
        .map(|row| row.get(0).map_err(|_| HandoverErrorCode::Internal))
        .transpose()
}

pub(super) fn expired_owner(
    store: &SqliteStore,
    task_id: &str,
    now: InstantUtc,
) -> Result<Option<(HandoverRuntimeBinding, String)>, HandoverErrorCode> {
    store.transaction(|tx| {
        let mut statement = tx.connection().prepare(
            "SELECT r.id, a.attempt_id, a.session_id, l.fence, l.expires_at, json_extract(e.payload_json,'$.hostId')
             FROM work_handover_requests r JOIN work_attempts a ON a.session_id=r.session_id
             JOIN work_leases l ON l.session_id=a.session_id AND l.state='active'
             JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id
             WHERE a.task_id=?1 AND r.consumed=0 AND json_extract(r.payload_json,'$.immediate')=1
             ORDER BY json_extract(r.payload_json,'$.requestedAt') DESC, r.id DESC LIMIT 1"
        ).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
        let mut rows = statement.query(params![task_id]).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
        let Some(row) = rows.next().map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))? else { return Ok(None) };
        let expires: String = row.get(4).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
        let expires: InstantUtc = expires.parse().map_err(|_| noko_session::store::StoreError::Backend("invalid lease expiry".into()))?;
        if expires >= now { return Ok(None); }
        let fence: i64 = row.get(3).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
        let binding = HandoverRuntimeBinding {
            task_id: task_id.to_owned(),
            attempt_id: row.get(1).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
            session_id: row.get(2).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
            fence: u64::try_from(fence).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
            host_id: row.get(5).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
        };
        let id = row.get(0).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
        Ok(Some((binding, id)))
    }).map_err(|_| HandoverErrorCode::Internal)
}
