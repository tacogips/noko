//! One-use launch authorization and node-start fencing.
use chrono::{DateTime, SecondsFormat, Utc};
use noko_store_sqlite::Tx;

use super::lease::credential_digest;
use crate::error::WorkStoreError;

/// Authorize a reserved attempt and replace its launch token with a report credential.
/// The caller owns the outer transaction. A savepoint prevents partial changes when
/// the lease cannot be updated, even if the caller elects to commit after an error.
pub fn authorize_launch_issuing_lease_credential(
    tx: &Tx<'_>,
    session_id: &str,
    launch_token: &[u8],
    lease_credential: &[u8],
    now: DateTime<Utc>,
) -> Result<(), WorkStoreError> {
    if launch_token.is_empty() || lease_credential.is_empty() {
        return Err(WorkStoreError::LaunchTokenInvalid);
    }
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_work_authorize")
        .map_err(backend)?;
    let result = (|| {
        reject_pending(tx, session_id)?;
        let changed = conn.execute(
            "UPDATE work_attempts SET launch_phase='authorized', launch_token_digest=NULL, authorized_at=?1, payload_json=CASE WHEN payload_json IS NULL THEN NULL ELSE json_set(payload_json,'$.launch.phase','authorized','$.launch.tokenDigest','','$.launch.authorizedAt',?1,'$.launch.updatedAt',?1) END WHERE session_id=?2 AND state='prepared' AND launch_phase='reserved' AND launch_token_digest=?3 AND EXISTS (SELECT 1 FROM work_leases l JOIN work_tasks t ON t.id=work_attempts.task_id WHERE l.session_id=work_attempts.session_id AND l.state='active' AND l.credential_digest IS NULL AND l.fence=t.fence)",
            rusqlite::params![now.to_rfc3339_opts(SecondsFormat::Millis, true), session_id, credential_digest(launch_token)],
        ).map_err(backend)?;
        if changed != 1 {
            return Err(WorkStoreError::LaunchTokenInvalid);
        }
        let changed = conn.execute(
            "UPDATE work_leases SET credential_digest=?1 WHERE session_id=?2 AND state='active' AND credential_digest IS NULL",
            rusqlite::params![credential_digest(lease_credential), session_id],
        ).map_err(backend)?;
        if changed != 1 {
            return Err(WorkStoreError::LaunchTokenInvalid);
        }
        Ok(())
    })();
    match result {
        Ok(()) => conn
            .execute_batch("RELEASE noko_work_authorize")
            .map_err(backend),
        Err(error) => {
            conn.execute_batch("ROLLBACK TO noko_work_authorize; RELEASE noko_work_authorize")
                .map_err(backend)?;
            Err(error)
        }
    }
}

/// Mark an authorized attempt started, provided cancellation has not been requested.
pub fn mark_node_started(
    tx: &Tx<'_>,
    session_id: &str,
    now: DateTime<Utc>,
) -> Result<(), WorkStoreError> {
    reject_pending(tx, session_id)?;
    let changed = tx.connection().execute(
        "UPDATE work_attempts SET launch_phase='nodeStarted', state='running', node_started_at=?1, payload_json=CASE WHEN payload_json IS NULL THEN NULL ELSE json_set(payload_json,'$.state','running','$.launch.phase','nodeStarted','$.launch.nodeStartedAt',?1,'$.launch.updatedAt',?1) END WHERE session_id=?2 AND state='prepared' AND launch_phase='authorized' AND EXISTS (SELECT 1 FROM work_leases l JOIN work_tasks t ON t.id=work_attempts.task_id WHERE l.session_id=work_attempts.session_id AND l.state='active' AND l.fence=t.fence)",
        rusqlite::params![now.to_rfc3339_opts(SecondsFormat::Millis, true), session_id],
    ).map_err(backend)?;
    if changed == 1 {
        Ok(())
    } else {
        Err(WorkStoreError::LaunchTokenInvalid)
    }
}

fn reject_pending(tx: &Tx<'_>, session_id: &str) -> Result<(), WorkStoreError> {
    let pending: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND (pending != 0 OR pending_handover != 0))",
        [session_id], |row| row.get(0),
    ).map_err(backend)?;
    if pending {
        Err(WorkStoreError::CancellationPending)
    } else {
        Ok(())
    }
}

fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}
