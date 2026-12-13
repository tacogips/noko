//! Payload reachability and guarded family deletion.
use crate::error::backend;
use crate::{
    policy::{FamilyDeletionInput, decide_family_deletion},
    tx::Tx,
};
use noko_session::{
    model::{SessionId, SessionStatus},
    store::{RuntimeTx, StoreError},
};
use noko_sqlitex::turso::params;
use std::collections::HashSet;

/// Sweep payloads without incoming execution, journal, or surviving fragment references.
pub fn release_unreferenced_payloads(tx: &Tx<'_>) -> Result<u64, StoreError> {
    release_scope(tx, None)
}

pub(crate) fn release_root(tx: &Tx<'_>, root: &str) -> Result<u64, StoreError> {
    release_scope(tx, Some(root))
}

fn release_scope(tx: &Tx<'_>, root: Option<&str>) -> Result<u64, StoreError> {
    let conn = tx.connection();
    let mut total = 0_u64;
    loop {
        let deleted = conn.prepare_cached("DELETE FROM workflow_runtime_payloads AS p WHERE (?1 IS NULL OR p.root_session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_nested_invocation_refs n WHERE n.root_session_id=p.root_session_id AND n.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payload_refs r WHERE r.root_session_id=p.root_session_id AND r.child_sha256=p.sha256)").map_err(backend)?.execute(params![root]).map_err(backend)?;
        total += deleted as u64;
        if deleted == 0 {
            return Ok(total);
        }
        conn.prepare_cached("DELETE FROM workflow_runtime_payload_refs AS r WHERE (?1 IS NULL OR r.root_session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payloads p WHERE p.root_session_id=r.root_session_id AND p.sha256=r.parent_sha256)").map_err(backend)?.execute(params![root]).map_err(backend)?;
    }
}

/// Delete a family only after checking all vetoes inside the caller's transaction.
pub fn delete_family(tx: &Tx<'_>, ids: &[SessionId]) -> Result<u64, StoreError> {
    let conn = tx.connection();
    let family: HashSet<&str> = ids.iter().map(SessionId::as_str).collect();
    let mut running = false;
    let mut pinned = false;
    let mut external = false;
    for id in ids {
        match tx.load_snapshot_tx(id) {
            Ok(snapshot) => running |= snapshot.status == SessionStatus::Running,
            Err(StoreError::NotFound) => (),
            Err(e) => return Err(e),
        }
        pinned |= conn
            .prepare_cached("SELECT EXISTS(SELECT 1 FROM definition_pins WHERE session_id=?1) OR EXISTS(SELECT 1 FROM workflow_loop_baselines WHERE session_id=?1)")
            .map_err(backend)?
            .query_row(
                params![id.as_str()],
                |r| r.get::<_, i64>(0).map(|v| v != 0),
            )
            .map_err(backend)?;
        let mut stmt = conn.prepare_cached("SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id=?1 UNION SELECT parent_session_id FROM workflow_nested_invocations WHERE child_session_id=?1 UNION SELECT child_session_id FROM workflow_nested_invocations WHERE parent_session_id=?1").map_err(backend)?;
        let rows = stmt
            .query_map(params![id.as_str()], |r| r.get::<_, String>(0))
            .map_err(backend)?;
        for row in rows {
            if !family.contains(row.map_err(backend)?.as_str()) {
                external = true;
            }
        }
    }
    decide_family_deletion(&FamilyDeletionInput {
        running,
        pinned,
        externally_referenced: external,
    })?;
    let mut removed = 0;
    for id in ids {
        conn.prepare_cached("DELETE FROM workflow_nested_invocation_refs WHERE invocation_key IN (SELECT invocation_key FROM workflow_nested_invocations WHERE parent_session_id=?1 OR child_session_id=?1)").map_err(backend)?.execute(params![id.as_str()]).map_err(backend)?;
        conn.prepare_cached("DELETE FROM workflow_nested_invocations WHERE parent_session_id=?1 OR child_session_id=?1").map_err(backend)?.execute(params![id.as_str()]).map_err(backend)?;
        conn.prepare_cached("DELETE FROM workflow_runtime_executions WHERE session_id=?1")
            .map_err(backend)?
            .execute(params![id.as_str()])
            .map_err(backend)?;
        conn.prepare_cached("DELETE FROM work_cancellations WHERE session_id=?1")
            .map_err(backend)?
            .execute(params![id.as_str()])
            .map_err(backend)?;
        conn.prepare_cached("DELETE FROM work_attempts WHERE session_id=?1")
            .map_err(backend)?
            .execute(params![id.as_str()])
            .map_err(backend)?;
        removed += conn
            .prepare_cached("DELETE FROM workflow_runtime_snapshots WHERE session_id=?1")
            .map_err(backend)?
            .execute(params![id.as_str()])
            .map_err(backend)? as u64;
    }
    for id in ids {
        let remaining: bool = conn
            .prepare_cached(
                "SELECT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE root_session_id=?1)",
            )
            .map_err(backend)?
            .query_row(params![id.as_str()], |row| {
                row.get::<_, i64>(0).map(|v| v != 0)
            })
            .map_err(backend)?;
        if !remaining {
            release_root(tx, id.as_str())?;
        }
    }
    Ok(removed)
}
