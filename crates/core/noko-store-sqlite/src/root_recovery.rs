//! Recovery of a claimed root run whose process is gone: reclaiming its stale
//! claim and settling the one step it left with an unknown effect.
use crate::{SqliteStore, attempt_proof, local_fanout_admission, session};
use chrono::{DateTime, Utc};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, INTERRUPTION_ACKNOWLEDGEMENT_KEY, InterruptedStep,
    SessionSnapshot, SessionStatus, StoreError,
};
use rusqlite::{OptionalExtension, params};

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// A Work attempt ends only through its own lease and report lifecycle, never
/// through run recovery, so recovery refuses it before touching any claim.
fn reject_work_owned(
    tx: &crate::Tx<'_>,
    session_id: &noko_session::SessionId,
) -> Result<(), StoreError> {
    let work = session::admission::read(tx, session_id)?
        .is_some_and(|admission| session::admission::is_work_owned(&admission));
    if work {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

impl SqliteStore {
    /// Claim a covered root run that a dead process left claimed.
    ///
    /// The caller must hold the exclusive host execution lock of the session,
    /// which proves that no process drives the old generation. Its live claim is
    /// fenced and a new generation reserved in one transaction. A step that
    /// never settled keeps blocking the claim until it is acknowledged.
    pub fn claim_orphaned(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        workflow: &str,
        admission: Option<&serde_json::Value>,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout_admission::reject_generic_claim(tx, &expected.session_id)?;
            reject_work_owned(tx, &expected.session_id)?;
            let (actual_workflow, actual) = session::load_owned(tx, &expected.session_id, owner)?
                .ok_or(StoreError::InvocationConflict)?;
            if actual_workflow != workflow
                || actual != *expected
                || actual.status.is_terminal()
                || session::admission::read(tx, &expected.session_id)?.as_ref() != admission
            {
                return Err(StoreError::InvocationConflict);
            }
            attempt_proof::fence_claims_in(tx, &expected.session_id)?;
            attempt_proof::insert_claim(tx, &expected.session_id, owner, generation)
        })
    }

    /// The running step of a root run that stopped before its attempt settled:
    /// no accepted output and an unsettled attempt proof.
    pub fn interrupted_root_step(
        &self,
        snapshot: &SessionSnapshot,
    ) -> Result<Option<InterruptedStep>, StoreError> {
        let running: Vec<_> = snapshot
            .executions
            .iter()
            .filter(|execution| execution.status == ExecutionStatus::Running)
            .collect();
        let [execution] = running.as_slice() else {
            return Ok(None);
        };
        if execution.accepted_output.is_some() {
            return Ok(None);
        }
        let unsettled: Option<bool> = self.transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT settled=0 FROM workflow_attempt_proofs WHERE session_id=?1 AND attempt_id=?2",
                    params![snapshot.session_id.as_str(), execution.execution_id.as_str()],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)
        })?;
        Ok((unsettled == Some(true)).then(|| InterruptedStep {
            session_id: snapshot.session_id.clone(),
            step_id: execution.step_id.clone(),
            execution_id: execution.execution_id.clone(),
        }))
    }

    /// End the interrupted attempt of a root run so that its step can run again:
    /// the attempt stays in the history as cancelled and marked, its proof is
    /// settled and the stale claim fenced. `reason` says who decided.
    ///
    /// The caller must hold the exclusive host execution lock of the session.
    pub fn settle_interrupted_root_step(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        execution: &ExecutionId,
        reason: &str,
        now: DateTime<Utc>,
    ) -> Result<SessionSnapshot, StoreError> {
        self.immediate_transaction(|tx| {
            reject_work_owned(tx, &expected.session_id)?;
            let (_, actual) = session::load_owned(tx, &expected.session_id, owner)?
                .ok_or(StoreError::InvocationConflict)?;
            if actual != *expected
                || actual.status != SessionStatus::Running
                || actual.parent_session_id.is_some()
            {
                return Err(StoreError::InvocationConflict);
            }
            let mut next = actual;
            let running = next
                .executions
                .iter()
                .filter(|entry| entry.status == ExecutionStatus::Running)
                .count();
            let entry = next
                .executions
                .iter_mut()
                .find(|entry| entry.status == ExecutionStatus::Running)
                .ok_or(StoreError::InvocationConflict)?;
            if running != 1 || &entry.execution_id != execution || entry.accepted_output.is_some()
            {
                return Err(StoreError::InvocationConflict);
            }
            entry.status = ExecutionStatus::Cancelled;
            entry.failure_kind = Some(FailureKind::Cancelled);
            entry.failure_reason = Some(reason.to_owned());
            entry.completed_at = Some(now);
            if !entry.metadata.is_object() {
                entry.metadata = serde_json::json!({});
            }
            entry.metadata[INTERRUPTION_ACKNOWLEDGEMENT_KEY] = serde_json::json!({
                "acknowledgedBy": owner,
                "acknowledgedAt": now,
            });
            next.updated_at = next.updated_at.max(now);
            session::save_claimed_authorized(tx, &next, false, None)?;
            let changed = tx
                .connection()
                .execute(
                    "UPDATE workflow_attempt_proofs SET settled=1 WHERE session_id=?1 AND owner=?2 AND attempt_id=?3 AND settled=0",
                    params![next.session_id.as_str(), owner, execution.as_str()],
                )
                .map_err(backend)?;
            if changed != 1 {
                return Err(StoreError::InvocationConflict);
            }
            attempt_proof::fence_claims_in(tx, &next.session_id)?;
            Ok(next)
        })
    }
}
