//! Durable, lease-bound handover at a drained runner boundary.

use noko_clock::Clock;
use noko_runner::runner::execution::SuspensionBoundary;
use noko_session::{SessionSnapshot, StoreError};
use noko_sqlitex::turso::params;
use noko_store_sqlite::SqliteStore;
use noko_work::{
    ids::AttemptId,
    workstore::report::{
        RequestedSuspensionInput, read_takeover_continuation, stage_requested_suspension,
    },
};
use noko_workflow::model::WorkflowGraph;

use super::{HandoverRuntimeBinding, RuntimeAttempt};

pub(super) struct WorkBoundary<'a> {
    pub attempt: &'a RuntimeAttempt,
    pub binding: &'a HandoverRuntimeBinding,
    pub store: &'a SqliteStore,
    pub credential: &'a [u8],
    pub graph: &'a WorkflowGraph,
    pub clock: &'a dyn Clock,
    pub claim: Option<(&'a str, &'a str)>,
    pub workflow_evidence: Option<&'a serde_json::Value>,
}

impl SuspensionBoundary for WorkBoundary<'_> {
    fn admit_continuation(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        let id = AttemptId::new(&self.binding.attempt_id)
            .map_err(|_| StoreError::Backend("invalid attempt".into()))?;
        self.attempt.stage_fenced(self.binding, false, || self.store.immediate_transaction(|tx| {
            let packet = read_takeover_continuation(tx, &id, self.binding.fence, self.credential, self.clock.now())
                .map_err(|e| StoreError::Backend(format!("takeover admission failed: {e}")))?
                .ok_or_else(|| StoreError::Backend("missing continuation".into()))?;
            let bound: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3 AND json_extract(payload_json, '$.kind')='placement' AND json_extract(payload_json, '$.hostId')=?4)",
                params![&format!("evidence-placement-{}", self.binding.attempt_id), &self.binding.task_id, &self.binding.session_id, &self.binding.host_id],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(|_| StoreError::Backend("runtime placement unavailable".into()))?;
            let (variables, metadata) = noko_work::handover::continuation::verify(&packet.contract)
                .map_err(|_| StoreError::InvocationConflict)?;
            noko_work::handover::continuation::verify_graph(&packet, self.graph)
                .map_err(|_| StoreError::InvocationConflict)?;
            let properties = &packet.contract.properties;
            if variables != snapshot.variables || metadata != snapshot.metadata || !bound || snapshot.session_id.as_str() != self.binding.session_id
                || properties.get("resumeStepId").and_then(serde_json::Value::as_str) != snapshot.current_step_id.as_ref().map(|id| id.as_str())
            {
                return Err(StoreError::Backend("continuation changed before admission".into()));
            }
            if let Some((owner, generation)) = self.claim {
                let admission = serde_json::json!({"kind":"workTakeover", "taskId":self.binding.task_id, "attemptId":self.binding.attempt_id, "sessionId":self.binding.session_id, "hostId":self.binding.host_id, "fence":self.binding.fence, "claimGeneration":generation, "workflowEvidence":self.workflow_evidence});
                noko_store_sqlite::attempt_proof::create_claimed_in(tx, snapshot, owner, snapshot.workflow_id.as_str(), &admission, generation)?;
            } else {
                noko_store_sqlite::session::create_new(tx, snapshot)?;
            }
            Ok(Some(()))
        }))?.ok_or_else(|| StoreError::Backend("attempt is no longer active".into()))
    }

    fn suspend(
        &self,
        expected: &SessionSnapshot,
        suspended: &SessionSnapshot,
    ) -> Result<bool, StoreError> {
        let attempt_id = AttemptId::new(&self.binding.attempt_id)
            .map_err(|_| StoreError::Backend("invalid attempt".into()))?;
        self.attempt.stage_fenced(self.binding, true, || {
            self.store.immediate_transaction(|tx| {
                let staged = stage_requested_suspension(tx, &RequestedSuspensionInput {
                    attempt_id: &attempt_id,
                    fence: self.binding.fence,
                    lease_credential: self.credential,
                    expected,
                    suspended,
                    graph: self.graph,
                    now: self.clock.now(),
                }).map_err(|error| StoreError::Backend(format!("suspension staging failed: {error}")))?;
                if staged.is_some() {
                    let bound: bool = tx.connection().query_row(
                        "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE a.attempt_id=?1 AND a.task_id=?2 AND a.session_id=?3 AND json_extract(e.payload_json, '$.kind')='placement' AND json_extract(e.payload_json, '$.hostId')=?4)",
                        params![&self.binding.attempt_id, &self.binding.task_id, &self.binding.session_id, &self.binding.host_id],
                        |row| row.get::<_, i64>(0).map(|v| v != 0),
                    ).map_err(|_| StoreError::Backend("runtime placement unavailable".into()))?;
                    if !bound {
                        return Err(StoreError::Backend("runtime placement mismatch".into()));
                    }
                }
                if staged.is_some() && let Some((owner, generation)) = self.claim {
                    noko_store_sqlite::attempt_proof::release_claimed_in_transaction(tx, suspended, suspended, owner, generation)?;
                }
                Ok(staged)
            })
        }).map(|packet| packet.is_some())
    }
}

impl WorkBoundary<'_> {
    pub(super) fn continuation(
        &self,
    ) -> Result<Option<noko_runner::runner::execution::InitialContinuation>, StoreError> {
        let id = AttemptId::new(&self.binding.attempt_id)
            .map_err(|_| StoreError::Backend("invalid attempt".into()))?;
        self.attempt.stage_fenced(self.binding, false, || self.store.immediate_transaction(|tx| {
            let packet = read_takeover_continuation(tx, &id, self.binding.fence, self.credential, self.clock.now())
                .map_err(|e| StoreError::Backend(format!("takeover admission failed: {e}")))?;
            let Some(packet) = packet else { return Ok(None) };
            let bound: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE a.attempt_id=?1 AND a.task_id=?2 AND a.session_id=?3 AND json_extract(e.payload_json, '$.kind')='placement' AND json_extract(e.payload_json, '$.hostId')=?4)",
                params![&self.binding.attempt_id, &self.binding.task_id, &self.binding.session_id, &self.binding.host_id], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(|_| StoreError::Backend("runtime placement unavailable".into()))?;
            if !bound { return Err(StoreError::Backend("runtime placement mismatch".into())); }
            if let Some(expected) = self.workflow_evidence {
                let source = packet.properties.get("fromSessionId").and_then(serde_json::Value::as_str).ok_or(StoreError::InvocationConflict)?;
                let admission: Vec<u8> = tx.connection().query_row("SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1", params![source], |row| row.get(0)).map_err(|_| StoreError::InvocationConflict)?;
                let admission: serde_json::Value = serde_json::from_slice(&admission).map_err(|_| StoreError::InvocationConflict)?;
                if admission.get("workflowEvidence") != Some(expected) { return Err(StoreError::InvocationConflict); }
            }
            let properties = &packet.contract.properties;
            let step = properties.get("resumeStepId").and_then(serde_json::Value::as_str).ok_or_else(|| StoreError::Backend("missing continuation step".into()))?;
            let step_id = noko_workflow::model::StepId::new(step).map_err(|_| StoreError::Backend("invalid continuation step".into()))?;
            let (variables, metadata) = noko_work::handover::continuation::verify(&packet.contract)
                .map_err(|_| StoreError::InvocationConflict)?;
            noko_work::handover::continuation::verify_graph(&packet, self.graph)
                .map_err(|_| StoreError::InvocationConflict)?;
            Ok(Some(noko_runner::runner::execution::InitialContinuation { step_id, variables, metadata }))
        }))
    }
}
