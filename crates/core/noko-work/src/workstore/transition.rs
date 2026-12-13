//! Shared admission checks for transactional remote attempt transitions.

use crate::{attempt::Attempt, error::WorkStoreError, task::Task};
use noko_sqlitex::turso::params;
use noko_sqlitex::turso::{Connection, OptionalExtension};
use noko_store_sqlite::Tx;

/// Admission failures for a durable attempt transition.
#[derive(Debug, thiserror::Error)]
pub enum TransitionError {
    #[error("work record not found")]
    NotFound,
    #[error("invalid work transition input")]
    InvalidInput,
    #[error("work transition conflicts with durable state")]
    Conflict,
    #[error("the lease does not authorize this report")]
    Unauthorized,
    #[error(transparent)]
    Store(#[from] WorkStoreError),
}

pub(super) fn backend(error: impl std::fmt::Display) -> TransitionError {
    crate::error::backend(error).into()
}

pub(super) fn num(value: u64) -> Result<i64, TransitionError> {
    i64::try_from(value).map_err(backend)
}

pub(super) fn state_label<T: serde::Serialize>(value: T) -> Result<String, TransitionError> {
    serde_json::to_value(value)
        .map_err(backend)?
        .as_str()
        .map(str::to_owned)
        .ok_or(TransitionError::Conflict)
}

pub(super) fn load_task(conn: &Connection, id: &str) -> Result<Task, TransitionError> {
    let row: Option<(String, i64, i64, String, String)> = conn
        .query_row(
            "SELECT intent_id, version, fence, state, payload_json FROM work_tasks WHERE id=?1",
            params![id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()
        .map_err(backend)?;
    let (intent, version, fence, state, payload) = row.ok_or(TransitionError::NotFound)?;
    let task: Task = serde_json::from_str(&payload).map_err(backend)?;
    if task.id.as_str() != id
        || task.intent_id.as_str() != intent
        || num(task.version)? != version
        || num(task.fence)? != fence
        || state_label(task.state)? != state
    {
        return Err(TransitionError::Conflict);
    }
    Ok(task)
}

pub(super) fn load_attempt(conn: &Connection, id: &str) -> Result<Attempt, TransitionError> {
    type Row = (
        String,
        String,
        i64,
        String,
        Option<String>,
        Option<i64>,
        String,
    );
    let row: Option<Row> = conn.query_row(
        "SELECT session_id,task_id,generation,state,launch_phase,superseded_by_fence,payload_json FROM work_attempts WHERE attempt_id=?1",
        params![id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?)),
    ).optional().map_err(backend)?;
    let (session, task, generation, state, phase, superseded, payload) =
        row.ok_or(TransitionError::NotFound)?;
    let attempt: Attempt = serde_json::from_str(&payload).map_err(backend)?;
    if attempt.id.as_str() != id
        || attempt.session_id != session
        || attempt.task_id.as_str() != task
        || num(attempt.generation)? != generation
        || state_label(attempt.state)? != state
        || attempt
            .launch
            .as_ref()
            .map(|launch| state_label(launch.phase))
            .transpose()?
            != phase
        || attempt.superseded_by_fence.map(num).transpose()? != superseded
    {
        return Err(TransitionError::Conflict);
    }
    Ok(attempt)
}

pub(super) fn update_task(
    conn: &Connection,
    task: &Task,
    prior_version: u64,
    prior_fence: u64,
) -> Result<(), TransitionError> {
    let changed = conn.execute(
        "UPDATE work_tasks SET version=?1,fence=?2,state=?3,payload_json=?4 WHERE id=?5 AND version=?6 AND fence=?7",
        noko_sqlitex::turso::params![num(task.version)?,num(task.fence)?,state_label(task.state)?,serde_json::to_string(task).map_err(backend)?,task.id.as_str(),num(prior_version)?,num(prior_fence)?],
    ).map_err(backend)?;
    require_one(changed)
}

pub(super) fn require_one(changed: usize) -> Result<(), TransitionError> {
    if changed == 1 {
        Ok(())
    } else {
        Err(TransitionError::Conflict)
    }
}

pub(super) fn advance(value: u64) -> Result<u64, TransitionError> {
    value.checked_add(1).ok_or(TransitionError::Conflict)
}

pub(super) fn atomic<T>(
    tx: &Tx<'_>,
    run: impl FnOnce() -> Result<T, TransitionError>,
) -> Result<T, TransitionError> {
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_work_remote_transition")
        .map_err(backend)?;
    match run() {
        Ok(value) => {
            conn.execute_batch("RELEASE noko_work_remote_transition")
                .map_err(backend)?;
            Ok(value)
        }
        Err(error) => {
            conn.execute_batch(
                "ROLLBACK TO noko_work_remote_transition; RELEASE noko_work_remote_transition",
            )
            .map_err(backend)?;
            Err(error)
        }
    }
}
