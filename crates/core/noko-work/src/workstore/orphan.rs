//! Transactional orphan fencing.
use chrono::{DateTime, SecondsFormat, Utc};
use noko_session::model::{FailureKind, SessionId, SessionStatus};
use noko_store_sqlite::{Tx, session};
use rusqlite::OptionalExtension;

use crate::{
    attempt::Attempt,
    enums::{AttemptState, LaunchPhase},
    error::WorkStoreError,
    task::Task,
};

/// Fence an expired live attempt, settle its session, and persist owner-loss evidence.
/// The enclosing transaction remains owned by the caller. A savepoint protects
/// against partial writes if the caller commits after this operation returns an error.
pub fn fence_orphan(
    tx: &Tx<'_>,
    session_id: &str,
    now: DateTime<Utc>,
) -> Result<u64, WorkStoreError> {
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_work_orphan")
        .map_err(backend)?;
    let result = fence_inner(tx, session_id, now);
    match result {
        Ok(fence) => {
            conn.execute_batch("RELEASE noko_work_orphan")
                .map_err(backend)?;
            Ok(fence)
        }
        Err(error) => {
            conn.execute_batch("ROLLBACK TO noko_work_orphan; RELEASE noko_work_orphan")
                .map_err(backend)?;
            Err(error)
        }
    }
}

type OrphanRow = (
    String,
    String,
    String,
    i64,
    i64,
    String,
    String,
    i64,
    String,
    String,
);

fn fence_inner(tx: &Tx<'_>, session_id: &str, now: DateTime<Utc>) -> Result<u64, WorkStoreError> {
    let conn = tx.connection();
    let row: Option<OrphanRow> = conn.query_row(
        "SELECT a.attempt_id,a.payload_json,t.payload_json,t.version,l.fence,l.expires_at,t.state,t.fence,a.state,a.launch_phase FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id JOIN work_leases l ON l.session_id=a.session_id WHERE a.session_id=?1 AND a.state IN ('prepared','running') AND l.state='active'",
        [session_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,r.get(7)?,r.get(8)?,r.get(9)?)),
    ).optional().map_err(backend)?;
    let (
        attempt_id,
        attempt_json,
        task_json,
        version,
        lease_fence,
        expires,
        state,
        task_fence,
        attempt_state,
        phase,
    ) = row.ok_or_else(|| WorkStoreError::Backend("live leased attempt not found".into()))?;
    let expires = DateTime::parse_from_rfc3339(&expires)
        .map_err(backend)?
        .to_utc();
    if expires >= now {
        return Err(WorkStoreError::Backend("lease has not expired".into()));
    }
    let mut task: Task = serde_json::from_str(&task_json).map_err(backend)?;
    let mut attempt: Attempt = serde_json::from_str(&attempt_json).map_err(backend)?;
    if task.id != attempt.task_id
        || attempt.id.as_str() != attempt_id
        || attempt.session_id != session_id
        || i64::try_from(task.version).ok() != Some(version)
        || i64::try_from(task.fence).ok() != Some(task_fence)
        || serde_json::to_value(attempt.state)
            .map_err(backend)?
            .as_str()
            != Some(attempt_state.as_str())
        || attempt
            .launch
            .as_ref()
            .map(|v| serde_json::to_value(v.phase))
            .transpose()
            .map_err(backend)?
            .as_ref()
            .and_then(serde_json::Value::as_str)
            != Some(phase.as_str())
        || serde_json::to_value(task.state).map_err(backend)?.as_str() != Some(state.as_str())
        || !matches!(
            attempt.state,
            AttemptState::Prepared | AttemptState::Running
        )
    {
        return Err(WorkStoreError::Backend(
            "inconsistent task or attempt record".into(),
        ));
    }
    let lease_fence = u64::try_from(lease_fence).map_err(backend)?;
    let next_fence = task
        .fence
        .max(lease_fence)
        .checked_add(1)
        .ok_or_else(|| WorkStoreError::Backend("fence overflow".into()))?;
    task.version = task
        .version
        .checked_add(1)
        .ok_or_else(|| WorkStoreError::Backend("version overflow".into()))?;
    task.fence = next_fence;
    attempt.state = AttemptState::Terminal;
    attempt.superseded_by_fence = Some(next_fence);
    let launch = attempt
        .launch
        .as_mut()
        .ok_or_else(|| WorkStoreError::Backend("missing launch metadata".into()))?;
    launch.phase = LaunchPhase::Fenced;
    launch.updated_at = now;
    let id = SessionId::new(session_id.to_owned()).map_err(backend)?;
    let mut snapshot = session::load(tx, &id).map_err(backend)?;
    if snapshot.status.is_terminal() || now < snapshot.updated_at {
        return Err(WorkStoreError::Backend("session cannot be fenced".into()));
    }
    snapshot.status = SessionStatus::Failed;
    snapshot.failure_kind = Some(FailureKind::Unknown("leaseLost".into()));
    snapshot.updated_at = now;
    session::save(tx, &snapshot).map_err(backend)?;
    attempt.outcome = Some(
        crate::evidence::projector::project(&attempt.id, &snapshot, &[])
            .map_err(backend)?
            .outcome,
    );
    let n = conn
        .execute(
            "UPDATE work_tasks SET fence=?1,version=?2,payload_json=?3 WHERE id=?4 AND version=?5",
            rusqlite::params![
                i64::try_from(next_fence).map_err(backend)?,
                i64::try_from(task.version).map_err(backend)?,
                serde_json::to_string(&task).map_err(backend)?,
                task.id.as_str(),
                version
            ],
        )
        .map_err(backend)?;
    if n != 1 {
        return Err(WorkStoreError::VersionConflict);
    }
    let n = conn.execute("UPDATE work_attempts SET state='terminal',launch_phase='fenced',superseded_by_fence=?1,payload_json=?2 WHERE session_id=?3 AND state IN ('prepared','running')",rusqlite::params![i64::try_from(next_fence).map_err(backend)?,serde_json::to_string(&attempt).map_err(backend)?,session_id]).map_err(backend)?;
    if n != 1 {
        return Err(WorkStoreError::VersionConflict);
    }
    let n = conn.execute("UPDATE work_leases SET state='fenced',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2",rusqlite::params![session_id,i64::try_from(lease_fence).map_err(backend)?]).map_err(backend)?;
    if n != 1 {
        return Err(WorkStoreError::VersionConflict);
    }
    let payload = serde_json::json!({"kind":"ownerLoss","attemptId":attempt_id,"previousFence":lease_fence,"fence":next_fence,"expiredAt":expires.to_rfc3339_opts(SecondsFormat::Millis,true),"observedAt":now.to_rfc3339_opts(SecondsFormat::Millis,true)});
    conn.execute(
        "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
        rusqlite::params![
            format!("evidence-{attempt_id}-owner-loss"),
            task.id.as_str(),
            session_id,
            serde_json::to_string(&payload).map_err(backend)?
        ],
    )
    .map_err(backend)?;
    Ok(next_fence)
}
fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}
