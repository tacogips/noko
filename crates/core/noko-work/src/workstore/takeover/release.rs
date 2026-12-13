//! Revert a takeover that never acquired a session snapshot.

use chrono::{DateTime, Utc};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;
use serde_json::{Value, json};

use super::*;

/// Identity and live lease credential authorizing a snapshot-less release.
pub struct ReleaseInput<'a> {
    pub attempt_id: &'a AttemptId,
    pub fence: u64,
    pub lease_credential: &'a [u8],
    pub now: DateTime<Utc>,
}

/// Fence and release a snapshot-less takeover, restoring its prior task state.
///
/// Runs atomically within the caller's immediate transaction. The reservation
/// must still own an unexpired lease, and no session snapshot may exist.
/// The sealed handover and any consumed answer reservation become available again.
/// The caller must stop any local startup or execution before releasing the lease.
/// Legacy reservations without prior task state evidence return `Conflict` and
/// cannot be released by this operation.
pub fn release_snapshotless(tx: &Tx<'_>, input: ReleaseInput<'_>) -> Result<(), TransitionError> {
    atomic(tx, || release_inner(tx, input))
}

fn release_inner(tx: &Tx<'_>, input: ReleaseInput<'_>) -> Result<(), TransitionError> {
    let conn = tx.connection();
    let mut attempt = load_attempt(conn, input.attempt_id.as_str())?;
    let (source_id, handover_id) = match &attempt.entry {
        AttemptEntry::Takeover {
            from_attempt_id,
            handover_id,
        } => (from_attempt_id.clone(), handover_id.clone()),
        _ => return Err(TransitionError::Conflict),
    };
    let mut task = load_task(conn, attempt.task_id.as_str())?;
    let launch = attempt.launch.as_ref().ok_or(TransitionError::Conflict)?;
    let releasable = matches!(
        (
            attempt.state,
            launch.phase,
            launch.node_started_at.is_some()
        ),
        (AttemptState::Prepared, LaunchPhase::Authorized, false)
            | (AttemptState::Running, LaunchPhase::NodeStarted, true)
    );
    if !releasable || task.state != TaskState::Running || task.fence != input.fence {
        return Err(TransitionError::Conflict);
    }
    let valid: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM work_leases WHERE session_id=?1 AND fence=?2 AND state='active' AND credential_digest=?3 AND julianday(expires_at)>julianday(?4)) AND NOT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?1)",
        params![attempt.session_id, num(input.fence)?, lease::credential_digest(input.lease_credential), input.now.to_rfc3339()], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !valid {
        return Err(TransitionError::Unauthorized);
    }
    let placement: String = conn
        .query_row(
            "SELECT payload_json FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3",
            params![
                format!("evidence-placement-{}", attempt.id),
                task.id.as_str(),
                attempt.session_id
            ],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?
        .ok_or(TransitionError::Conflict)?;
    let placement: Value = serde_json::from_str(&placement).map_err(backend)?;
    let prior: TaskState = serde_json::from_value(
        placement
            .get("priorTaskState")
            .cloned()
            .ok_or(TransitionError::Conflict)?,
    )
    .map_err(backend)?;
    if !matches!(prior, TaskState::Waiting | TaskState::Scheduled) {
        return Err(TransitionError::Conflict);
    }
    let (version, fence) = (task.version, task.fence);
    task.version = advance(version)?;
    task.fence = advance(fence)?;
    task.state = prior;
    update_task(conn, &task, version, fence)?;
    let mut source = load_attempt(conn, source_id.as_str())?;
    if source.state != AttemptState::Reconciled || source.superseded_by_fence != Some(fence - 1) {
        return Err(TransitionError::Conflict);
    }
    source.superseded_by_fence = Some(task.fence);
    require_one(
        conn.execute(
            "UPDATE work_attempts SET superseded_by_fence=?1,payload_json=?2 WHERE attempt_id=?3",
            params![
                num(task.fence)?,
                serde_json::to_string(&source).map_err(backend)?,
                source.id.as_str()
            ],
        )
        .map_err(backend)?,
    )?;
    attempt.state = AttemptState::Reconciled;
    attempt.superseded_by_fence = Some(task.fence);
    let launch = attempt.launch.as_mut().ok_or(TransitionError::Conflict)?;
    launch.phase = LaunchPhase::Terminal;
    launch.updated_at = input.now;
    require_one(conn.execute("UPDATE work_attempts SET state='reconciled',launch_phase='terminal',superseded_by_fence=?1,payload_json=?2 WHERE attempt_id=?3 AND state IN ('prepared','running')", params![num(task.fence)?,serde_json::to_string(&attempt).map_err(backend)?,attempt.id.as_str()]).map_err(backend)?)?;
    require_one(conn.execute("UPDATE work_leases SET state='released',credential_digest=NULL WHERE session_id=?1 AND fence=?2 AND state='active'", params![attempt.session_id,num(fence)?]).map_err(backend)?)?;
    require_one(conn.execute("UPDATE work_handovers SET status='sealed' WHERE id=?1 AND task_id=?2 AND status='transferred'",params![handover_id.as_str(),task.id.as_str()]).map_err(backend)?)?;
    if prior == TaskState::Scheduled {
        require_one(conn.execute("UPDATE work_pending_reservations SET consumed=0,payload_json=CASE WHEN json_type(payload_json,'$.scheduledVersion') IS NULL THEN payload_json ELSE json_set(payload_json,'$.scheduledVersion',?1) END WHERE task_id=?2 AND consumed=1 AND json_extract(payload_json,'$.handoverId')=?3",params![num(task.version)?, task.id.as_str(),handover_id.as_str()]).map_err(backend)?)?;
    }
    conn.execute(
        "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
        params![
            format!("evidence-takeover-release-{}", attempt.id),
            task.id.as_str(),
            attempt.session_id,
            json!({"kind":"snapshotlessTakeoverRelease","at":input.now}).to_string()
        ],
    )
    .map_err(backend)?;
    Ok(())
}
