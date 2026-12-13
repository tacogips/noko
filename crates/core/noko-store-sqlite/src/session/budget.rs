//! Atomic extension of an exhausted session's admitted step budget.
use super::{SqliteStore, admission, backend, load_owned};
use noko_session::{
    ExecutionStatus, FailureKind, SessionId, SessionSnapshot, SessionStatus, StoreError,
};
use noko_sqlitex::turso::params;
use serde_json::{Value, json};

impl SqliteStore {
    /// Extend an exhausted budget only while the exact owned snapshot is settled.
    pub fn extend_exhausted_step_budget(
        &self,
        id: &SessionId,
        owner: &str,
        expected: &SessionSnapshot,
        max_steps: u64,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let (_, snapshot) = load_owned(tx, id, owner)?.ok_or(StoreError::NotFound)?;
            if &snapshot != expected
                || snapshot.status != SessionStatus::Failed
                || snapshot.failure_kind != Some(FailureKind::MaxStepsExceeded)
                || snapshot.current_step_id.is_none()
                || snapshot.executions.iter().any(|e| e.status == ExecutionStatus::Running)
            {
                return Err(StoreError::InvocationConflict);
            }
            crate::attempt_proof::require_settled(tx, id, owner)?;
            let busy: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase != 'released') OR EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND (pending OR pending_handover))",
                params![id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if busy { return Err(StoreError::InvocationConflict); }
            let mut admitted = admission::read(tx, id)?.ok_or(StoreError::InvocationConflict)?;
            let old = snapshot
                .metadata
                .pointer("/_nokoRecoveryWitness/maxSteps")
                .ok_or(StoreError::InvocationConflict)?;
            if admitted.get("maxSteps") != Some(old)
                || !(old.is_null() || old.as_u64().is_some_and(|n| max_steps > n))
                || max_steps <= snapshot.executions.len() as u64
            {
                return Err(StoreError::InvocationConflict);
            }
            admitted["maxSteps"] = json!(max_steps);
            let admission_bytes = admission::encode(&admitted)?;
            let header: String = tx.connection().query_row(
                "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1",
                params![id.as_str()], |row| row.get(0),
            ).map_err(backend)?;
            let mut header: Value = serde_json::from_str(&header).map_err(backend)?;
            let witness = header.pointer_mut("/metadata/_nokoRecoveryWitness/maxSteps").ok_or(StoreError::InvocationConflict)?;
            *witness = json!(max_steps);
            header["status"] = serde_json::to_value(SessionStatus::Suspended).map_err(backend)?;
            header["failureKind"] = Value::Null;
            tx.connection().execute(
                "UPDATE workflow_execution_admissions SET admission_json=?2 WHERE session_id=?1",
                params![id.as_str(), admission_bytes],
            ).map_err(backend)?;
            tx.connection().execute(
                "UPDATE workflow_runtime_snapshots SET header_json=?2 WHERE session_id=?1",
                params![id.as_str(), serde_json::to_string(&header).map_err(backend)?],
            ).map_err(backend)?;
            Ok(())
        })
    }
}
