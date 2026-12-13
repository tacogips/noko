use crate::store::SpecialistError;
use noko_session::{
    model::{SessionId, SessionSnapshot, SessionStatus},
    store::RuntimeTx,
};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchState {
    Prepared,
    Running,
    Completed,
    RecoveryRequired,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LaunchPhase {
    Preflighted,
    LaunchAuthorized,
    MonitorBound,
    NodeStarted,
}
impl LaunchPhase {
    fn rank(self) -> i64 {
        match self {
            Self::Preflighted => 0,
            Self::LaunchAuthorized => 1,
            Self::MonitorBound => 2,
            Self::NodeStarted => 3,
        }
    }
}

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn launch_rank(phase: super::LaunchPhase) -> i64 {
        phase.rank()
    }
}

pub fn init_dispatch_schema_tx(tx: &mut Tx<'_>) -> Result<(), SpecialistError> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_dispatches (
        dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, child_session_id TEXT NOT NULL UNIQUE,
        state TEXT NOT NULL, launch_phase INTEGER NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS specialist_dispatch_child_unique
        ON specialist_dispatches(child_session_id);",
    )?;
    Ok(())
}

/// Reserve a child in the caller transaction.
///
/// The caller must propagate errors to the outer transaction so all writes roll back.
pub fn reserve_dispatch_tx(
    tx: &mut Tx<'_>,
    dispatch_id: &str,
    task_id: &str,
    child: &SessionSnapshot,
) -> Result<(), SpecialistError> {
    if child.status != SessionStatus::Created || !child.executions.is_empty() {
        return Err(SpecialistError::InvalidTransition);
    }
    let exists: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM specialist_dispatches WHERE dispatch_id=?1 OR child_session_id=?2)",
        params![dispatch_id, child.session_id.as_str()],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )?;
    let snapshot_exists: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?1)",
        params![child.session_id.as_str()],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )?;
    if exists || snapshot_exists {
        return Err(SpecialistError::Conflict(
            "dispatch or child session already exists".into(),
        ));
    }
    tx.connection().execute("INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) VALUES(?1,?2,?3,'prepared',0)", params![dispatch_id,task_id,child.session_id.as_str()])?;
    tx.save_snapshot_tx(child)
        .map_err(|e| SpecialistError::Store(e.to_string()))?;
    Ok(())
}

/// Reserve a dispatch and child identifier without creating a runtime snapshot.
/// The execution provider creates the snapshot when the child is launched.
pub fn reserve_dispatch_id_tx(
    tx: &mut Tx<'_>,
    dispatch_id: &str,
    task_id: &str,
    child: &SessionId,
) -> Result<(), SpecialistError> {
    let exists: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM specialist_dispatches WHERE dispatch_id=?1 OR child_session_id=?2) OR EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?2)",
        params![dispatch_id, child.as_str()],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )?;
    if exists {
        return Err(SpecialistError::Conflict(
            "dispatch or child session already exists".into(),
        ));
    }
    tx.connection().execute("INSERT INTO specialist_dispatches(dispatch_id,task_id,child_session_id,state,launch_phase) VALUES(?1,?2,?3,'prepared',0)", params![dispatch_id,task_id,child.as_str()])?;
    Ok(())
}

pub fn advance_launch_phase_tx(
    tx: &mut Tx<'_>,
    dispatch_id: &str,
    next: LaunchPhase,
) -> Result<(), SpecialistError> {
    let row: Option<(String, i64)> = tx
        .connection()
        .query_row(
            "SELECT state,launch_phase FROM specialist_dispatches WHERE dispatch_id=?1",
            params![dispatch_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let (state, current) = row.ok_or(SpecialistError::NotFound)?;
    if state != "prepared" || next.rank() != current + 1 {
        return Err(SpecialistError::InvalidLaunchPhase);
    }
    tx.connection().execute("UPDATE specialist_dispatches SET launch_phase=?2,state=CASE WHEN ?2=3 THEN 'running' ELSE state END WHERE dispatch_id=?1 AND state='prepared' AND launch_phase=?3",params![dispatch_id,next.rank(),current])?;
    Ok(())
}

pub fn reopen_unstarted_tx(tx: &mut Tx<'_>, dispatch_id: &str) -> Result<(), SpecialistError> {
    let row: Option<(String,i64,String)> = tx.connection().query_row("SELECT state,launch_phase,child_session_id FROM specialist_dispatches WHERE dispatch_id=?1",params![dispatch_id],|r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
    let (state, phase, id) = row.ok_or(SpecialistError::NotFound)?;
    if state != "prepared" || phase >= LaunchPhase::NodeStarted.rank() {
        return Err(SpecialistError::InvalidTransition);
    }
    let id = SessionId::new(&id).map_err(|e| SpecialistError::Store(e.to_string()))?;
    let child = tx
        .load_snapshot_tx(&id)
        .map_err(|e| SpecialistError::Store(e.to_string()))?;
    if child.status != SessionStatus::Created || !child.executions.is_empty() {
        return Err(SpecialistError::InvalidTransition);
    }
    tx.connection().execute("UPDATE specialist_dispatches SET launch_phase=0 WHERE dispatch_id=?1 AND state='prepared' AND launch_phase=?2", params![dispatch_id,phase])?;
    let monitors_exist: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='specialist_monitors')",
        [],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )?;
    if monitors_exist {
        tx.connection().execute(
            "DELETE FROM specialist_monitors WHERE dispatch_id=?1",
            params![dispatch_id],
        )?;
    }
    Ok(())
}

pub fn finish_dispatch_tx(
    tx: &mut Tx<'_>,
    dispatch_id: &str,
    state: DispatchState,
) -> Result<(), SpecialistError> {
    let next = match state {
        DispatchState::Completed => "completed",
        DispatchState::RecoveryRequired => "recovery_required",
        DispatchState::Prepared | DispatchState::Running => {
            return Err(SpecialistError::InvalidTransition);
        }
    };
    let changed = tx.connection().execute(
        "UPDATE specialist_dispatches SET state=?2 WHERE dispatch_id=?1 AND state='running'",
        params![dispatch_id, next],
    )?;
    if changed != 1 {
        return Err(SpecialistError::InvalidTransition);
    }
    Ok(())
}
