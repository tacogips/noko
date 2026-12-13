//! One-use launch authorization and node-start fencing.
use chrono::{DateTime, SecondsFormat, Utc};
use noko_sqlitex::turso::params;
use noko_store_sqlite::Tx;

use super::lease::credential_digest;
use crate::error::{WorkStoreError, backend};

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
            noko_sqlitex::turso::params![now.to_rfc3339_opts(SecondsFormat::Millis, true), session_id, credential_digest(launch_token)],
        ).map_err(backend)?;
        if changed != 1 {
            return Err(WorkStoreError::LaunchTokenInvalid);
        }
        let changed = conn.execute(
            "UPDATE work_leases SET credential_digest=?1 WHERE session_id=?2 AND state='active' AND credential_digest IS NULL",
            noko_sqlitex::turso::params![credential_digest(lease_credential), session_id],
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

/// Authenticated authority and compare-and-swap token for a reserved recovery.
/// The host identity must come from the authenticated caller, not request data.
pub struct RecoverPreLaunch<'a> {
    pub host_id: &'a str,
    pub task_id: &'a str,
    pub attempt_id: &'a str,
    pub session_id: &'a str,
    pub expected_version: u64,
    pub expected_fence: u64,
    /// Digest observed in the durable reservation before this recovery request.
    pub expected_token_digest: &'a str,
    /// Fresh, caller-generated secret; returned to the caller only after commit.
    pub replacement_token: &'a [u8],
    pub now: DateTime<Utc>,
}

/// Reissue a reserved launch credential without changing modeled lifecycle state.
/// The caller authenticates the host and owns an immediate transaction. The
/// expected digest makes stale or repeated recovery requests fail closed.
pub fn recover_pre_launch(tx: &Tx<'_>, input: RecoverPreLaunch<'_>) -> Result<(), WorkStoreError> {
    let version =
        i64::try_from(input.expected_version).map_err(|_| WorkStoreError::LaunchTokenInvalid)?;
    let fence =
        i64::try_from(input.expected_fence).map_err(|_| WorkStoreError::LaunchTokenInvalid)?;
    let replacement = credential_digest(input.replacement_token);
    if input.host_id.trim().is_empty()
        || input.replacement_token.len() < 32
        || input.expected_token_digest.len() != 64
        || replacement == input.expected_token_digest
    {
        return Err(WorkStoreError::LaunchTokenInvalid);
    }
    reject_pending(tx, input.session_id)?;
    let changed = tx.connection().execute(
        "UPDATE work_attempts SET launch_token_digest=?1, payload_json=json_remove(json_set(payload_json,'$.id',attempt_id,'$.taskId',task_id,'$.sessionId',session_id,'$.generation',generation,'$.state',state,'$.launch.phase',launch_phase,'$.launch.tokenDigest',?1,'$.launch.updatedAt',?2,'$.supersededByFence',superseded_by_fence),'$.launch.authorizedAt','$.launch.nodeStartedAt') WHERE session_id=?3 AND attempt_id=?4 AND task_id=?5 AND state='prepared' AND launch_phase='reserved' AND generation IS NOT NULL AND superseded_by_fence IS NULL AND authorized_at IS NULL AND node_started_at IS NULL AND launch_token_digest=?6 AND payload_json IS NOT NULL AND json_valid(payload_json) AND json_type(payload_json,'$.launch')='object' AND EXISTS (SELECT 1 FROM work_tasks t JOIN work_leases l ON l.session_id=work_attempts.session_id WHERE t.id=work_attempts.task_id AND t.state='running' AND t.version=?7 AND t.fence=?8 AND l.fence=t.fence AND l.state='active' AND l.credential_digest IS NULL AND julianday(l.expires_at)>julianday(?2)) AND EXISTS (SELECT 1 FROM work_evidence e WHERE e.id='evidence-placement-' || work_attempts.attempt_id AND e.task_id=work_attempts.task_id AND e.session_id=work_attempts.session_id AND json_valid(e.payload_json) AND json_extract(e.payload_json,'$.kind')='placement' AND json_extract(e.payload_json,'$.hostId')=?9) AND NOT EXISTS (SELECT 1 FROM work_cancellations c WHERE c.session_id=work_attempts.session_id AND (c.pending != 0 OR c.pending_handover != 0))",
        noko_sqlitex::turso::params![replacement, input.now.to_rfc3339_opts(SecondsFormat::Millis, true), input.session_id, input.attempt_id, input.task_id, input.expected_token_digest, version, fence, input.host_id],
    ).map_err(backend)?;
    if changed == 1 {
        Ok(())
    } else {
        Err(WorkStoreError::LaunchTokenInvalid)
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
        noko_sqlitex::turso::params![now.to_rfc3339_opts(SecondsFormat::Millis, true), session_id],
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
        params![session_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if pending {
        Err(WorkStoreError::CancellationPending)
    } else {
        Ok(())
    }
}
