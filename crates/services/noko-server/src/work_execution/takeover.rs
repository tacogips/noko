//! Trusted host transfer of an existing, credential-bound takeover into ingress.
use super::{ClaimedWorkAttempt, QueuedWork, WorkAdmissionError, WorkExecutionError, WorkLauncher};
use noko_session::{SessionSnapshot, StoreError};
use noko_sqlitex::turso::params;
use noko_work::{
    ids::AttemptId,
    workstore::{
        report::read_takeover_continuation,
        takeover::{ReleaseInput, release_snapshotless},
    },
};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};

pub(super) struct DispatchGuard {
    inflight: Arc<Mutex<HashSet<String>>>,
    session: String,
}

impl Drop for DispatchGuard {
    fn drop(&mut self) {
        if let Ok(mut inflight) = self.inflight.lock() {
            inflight.remove(&self.session);
        }
    }
}

impl WorkLauncher {
    /// Enqueue an already authorized local successor. This is a host-only port:
    /// callers must select the local host and own the credential transfer.
    /// Queue capacity is reserved before validation. An exact retry can recover
    /// a lost queue item; session admission remains the durable single-use fence.
    /// The host must retain the original credential in zeroizing custody until
    /// admission so it can retry the exact reservation after queue loss.
    pub fn takeover(
        &self,
        attempt: ClaimedWorkAttempt,
        now: noko_clock::InstantUtc,
    ) -> Result<
        tokio::sync::oneshot::Receiver<Result<SessionSnapshot, WorkExecutionError>>,
        WorkAdmissionError,
    > {
        if self.local_host.as_deref() != Some(attempt.binding.host_id.as_str())
            || attempt.binding.host_id.is_empty()
        {
            return Err(WorkAdmissionError::Unauthorized);
        }
        let permit = self
            .sender
            .try_reserve()
            .map_err(|_| WorkAdmissionError::Unavailable)?;
        let guard = {
            let mut inflight = self
                .takeover_inflight
                .lock()
                .map_err(|_| WorkAdmissionError::Unavailable)?;
            if !inflight.insert(attempt.binding.session_id.clone()) {
                return Err(WorkAdmissionError::Unauthorized);
            }
            DispatchGuard {
                inflight: self.takeover_inflight.clone(),
                session: attempt.binding.session_id.clone(),
            }
        };
        if attempt.owner.is_empty()
            || attempt.generation.is_empty()
            || attempt.workflow_name.is_empty()
        {
            return Err(WorkAdmissionError::Unauthorized);
        }
        let evidence = self.store.immediate_transaction(|tx| {
            validate_takeover(tx, &attempt, now, false)?;
            predecessor_evidence(tx, &attempt)
        })?;
        // A refused successor is not queued, so it writes no session row, and
        // the attempt and lease reserved for it are released.
        if let Err(refusal) = self.preflight_callees(&attempt.workflow_name, evidence.as_ref()) {
            self.release_refused_successor(&attempt, now)?;
            return Err(refusal);
        }
        let (result, receiver) = tokio::sync::oneshot::channel();
        permit.send(QueuedWork {
            predecessor: None,
            _takeover_guard: Some(guard),
            attempt,
            result,
        });
        Ok(receiver)
    }

    /// Fence the snapshotless successor and return its task and handover to the
    /// state before the takeover, so a repaired graph can be taken over again.
    fn release_refused_successor(
        &self,
        attempt: &ClaimedWorkAttempt,
        now: noko_clock::InstantUtc,
    ) -> Result<(), WorkAdmissionError> {
        let id = AttemptId::new(&attempt.binding.attempt_id)
            .map_err(|_| WorkAdmissionError::Unauthorized)?;
        self.store.immediate_transaction(|tx| {
            release_snapshotless(
                tx,
                ReleaseInput {
                    attempt_id: &id,
                    fence: attempt.binding.fence,
                    lease_credential: &attempt.credential,
                    now,
                },
            )
            .map_err(|error| StoreError::Backend(format!("refused successor release: {error}")))
        })?;
        Ok(())
    }
}

/// The workflow evidence the predecessor was admitted with. The successor
/// inherits it, so an unbound launcher can see that it calls other workflows.
fn predecessor_evidence(
    tx: &noko_store_sqlite::Tx<'_>,
    attempt: &ClaimedWorkAttempt,
) -> Result<Option<serde_json::Value>, StoreError> {
    let evidence: Option<String> = tx
        .connection()
        .query_row(
            "SELECT json_extract(d.admission_json,'$.workflowEvidence') FROM work_attempts a JOIN work_attempts s ON s.attempt_id=json_extract(a.payload_json,'$.entry.fromAttemptId') JOIN workflow_execution_admissions d ON d.session_id=s.session_id WHERE a.attempt_id=?1",
            params![&attempt.binding.attempt_id],
            |row| row.get(0),
        )
        .map_err(|_| StoreError::InvocationConflict)?;
    evidence
        .map(|evidence| serde_json::from_str(&evidence).map_err(|_| StoreError::InvocationConflict))
        .transpose()
}

/// Check the exact durable successor, owner, placement, and admission evidence.
pub(super) fn validate_takeover(
    tx: &noko_store_sqlite::Tx<'_>,
    attempt: &ClaimedWorkAttempt,
    now: noko_clock::InstantUtc,
    resolve_owner: bool,
) -> Result<String, StoreError> {
    let id =
        AttemptId::new(&attempt.binding.attempt_id).map_err(|_| StoreError::InvocationConflict)?;
    let packet =
        read_takeover_continuation(tx, &id, attempt.binding.fence, &attempt.credential, now)
            .map_err(|_| StoreError::InvocationConflict)?
            .ok_or(StoreError::InvocationConflict)?;
    let source = packet
        .properties
        .get("fromSessionId")
        .and_then(serde_json::Value::as_str)
        .ok_or(StoreError::InvocationConflict)?;
    let owner = if resolve_owner {
        tx.connection()
            .query_row(
                "SELECT owner FROM workflow_execution_owners WHERE session_id=?1",
                params![source],
                |row| row.get::<_, String>(0),
            )
            .map_err(|_| StoreError::InvocationConflict)?
    } else {
        attempt.owner.clone()
    };
    if owner.is_empty() {
        return Err(StoreError::InvocationConflict);
    }
    let valid: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id JOIN workflow_execution_owners o ON o.session_id=?1 JOIN workflow_execution_admissions d ON d.session_id=o.session_id JOIN workflow_session_claims c ON c.session_id=o.session_id AND c.owner=o.owner WHERE a.attempt_id=?2 AND a.task_id=?3 AND a.session_id=?4 AND json_extract(e.payload_json,'$.kind')='placement' AND json_extract(e.payload_json,'$.hostId')=?5 AND o.owner=?6 AND o.workflow_name=?7 AND json_extract(d.admission_json,'$.taskId')=?3 AND json_extract(d.admission_json,'$.sessionId')=?1 AND json_extract(d.admission_json,'$.claimGeneration')=c.generation)",
        params![source, &attempt.binding.attempt_id, &attempt.binding.task_id, &attempt.binding.session_id, &attempt.binding.host_id, &owner, &attempt.workflow_name], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(|_| StoreError::InvocationConflict)?;
    if !valid {
        return Err(StoreError::InvocationConflict);
    }
    let already_admitted: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_execution_owners WHERE session_id=?1)",
            params![&attempt.binding.session_id],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(|_| StoreError::InvocationConflict)?;
    if already_admitted {
        return Err(StoreError::InvocationConflict);
    }
    Ok(owner)
}
