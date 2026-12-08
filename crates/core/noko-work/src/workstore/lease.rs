//! Lease fencing and single-use report credentials.
use chrono::{DateTime, SecondsFormat, Utc};
use noko_store_sqlite::Tx;
use ring::digest::{SHA256, digest};

use crate::error::WorkStoreError;

/// Compute the stored SHA-256 digest of an opaque lease credential.
#[must_use]
pub fn credential_digest(credential: &[u8]) -> String {
    let digest = digest(&SHA256, credential);
    let mut result = String::with_capacity(64);
    for byte in digest.as_ref() {
        use std::fmt::Write;
        // Writing to a String cannot fail.
        let _ = write!(result, "{byte:02x}");
    }
    result
}

/// Extend an active lease only while its attempt and task still hold the fence.
/// All times are supplied by the caller's clock; an already expired lease cannot
/// be revived by a delayed heartbeat. A lease is live strictly before its expiry;
/// from that instant on it is eligible for orphan fencing.
pub fn heartbeat(
    tx: &Tx<'_>,
    session_id: &str,
    fence: u64,
    now: DateTime<Utc>,
    expires_at: DateTime<Utc>,
) -> Result<bool, WorkStoreError> {
    if expires_at <= now {
        return Ok(false);
    }
    let fence =
        i64::try_from(fence).map_err(|_| WorkStoreError::Backend("fence out of range".into()))?;
    let changed = tx.connection().execute(
        "UPDATE work_leases SET expires_at=CASE WHEN julianday(?1)>julianday(expires_at) THEN ?1 ELSE expires_at END WHERE session_id=?2 AND fence=?3 AND state='active' AND julianday(expires_at)>julianday(?4) AND EXISTS (SELECT 1 FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id WHERE a.session_id=work_leases.session_id AND a.state IN ('prepared','running') AND t.fence=work_leases.fence)",
        rusqlite::params![expires_at.to_rfc3339_opts(SecondsFormat::Millis, true), session_id, fence, now.to_rfc3339_opts(SecondsFormat::Millis, true)],
    ).map_err(backend)?;
    Ok(changed == 1)
}

/// Atomically consume an active lease's report credential; replay returns false.
pub fn claim_lease_for_report(
    tx: &Tx<'_>,
    session_id: &str,
    fence: u64,
    credential: &[u8],
) -> Result<bool, WorkStoreError> {
    let fence =
        i64::try_from(fence).map_err(|_| WorkStoreError::Backend("fence out of range".into()))?;
    let changed = tx.connection().execute(
        "UPDATE work_leases SET credential_digest=NULL WHERE session_id=?1 AND fence=?2 AND state='active' AND credential_digest=?3 AND EXISTS (SELECT 1 FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id WHERE a.session_id=work_leases.session_id AND a.state IN ('prepared','running') AND t.fence=work_leases.fence)",
        rusqlite::params![session_id, fence, credential_digest(credential)],
    ).map_err(backend)?;
    Ok(changed == 1)
}

fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}
