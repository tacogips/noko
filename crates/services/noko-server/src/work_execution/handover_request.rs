//! Handover requests bound to one scheduler-owned Work execution.
use noko_sqlitex::turso::params;
use std::sync::Arc;

use noko_clock::Clock;
use noko_graphql::handover::HandoverRuntimeBinding;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, PluginExecutor,
};
use noko_store_sqlite::SqliteStore;
use noko_work::workstore::request::{self, RequestInput};
use noko_workflow::{model::WorkflowId, plugin::AuthorizedPluginTarget};
use serde_json::Value;

pub(super) struct WorkHandoverExecutor {
    pub fallback: Arc<dyn PluginExecutor>,
    pub store: Arc<SqliteStore>,
    pub clock: Arc<dyn Clock>,
    pub binding: HandoverRuntimeBinding,
    pub owner: String,
    pub generation: String,
    pub credential_digest: String,
    pub workflow: WorkflowId,
    pub evidence: String,
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized handover request".into())
}
pub(super) fn is_handover(target: &AuthorizedPluginTarget) -> bool {
    matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/handover-request")
}
impl PluginExecutor for WorkHandoverExecutor {
    fn supports_step_timeout(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.fallback.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.fallback.step_teardown_verified(id, target)
    }
    fn git_capability_digest(
        &self,
        id: &WorkflowId,
        target: &AuthorizedPluginTarget,
        base: &str,
    ) -> Result<Option<String>, AdapterError> {
        self.fallback.git_capability_digest(id, target, base)
    }
    fn execute_git_finalization<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        self.fallback
            .execute_git_finalization(target, request, authored, context, record)
    }
    fn execute_with_events<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        events: Option<Arc<dyn noko_session::PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute_with_events(target, request, events)
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute(target, request)
    }
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if !is_handover(target) {
                return self
                    .fallback
                    .execute_for_step(target, request, authored, context)
                    .await;
            }
            if context.workflow_id != &self.workflow {
                return Err(invalid());
            }
            self.request(request, authored, context.step_id, false)
                .await
        })
    }
}

impl WorkHandoverExecutor {
    /// Record a request made by a called workflow for this root attempt. Only
    /// the root can suspend, at the step where the pending call returns.
    pub(super) async fn request_from_callee(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
        step_id: &noko_workflow::model::StepId,
    ) -> Result<NodeOutcome, AdapterError> {
        self.request(request, authored, step_id, true).await
    }

    fn caller_resume_step(&self) -> Result<String, AdapterError> {
        self.store
            .immediate_transaction(|tx| {
                tx.connection()
                    .query_row(
                        "SELECT json_extract(wave_json,'$.join') FROM workflow_local_fanout_waves WHERE parent_session_id=?1 ORDER BY rowid DESC LIMIT 1",
                        params![self.binding.session_id.as_str()],
                        |row| row.get::<_, String>(0),
                    )
                    .map_err(|_| noko_session::StoreError::InvocationConflict)
            })
            .map_err(|_| invalid())
    }

    async fn request(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
        step_id: &noko_workflow::model::StepId,
        from_callee: bool,
    ) -> Result<NodeOutcome, AdapterError> {
        if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
            return Err(invalid());
        }
        let mut envelope = authored.config.cloned().unwrap_or_default();
        if let Some(input) = request.input.as_object() {
            for key in [
                "reason",
                "question",
                "presence",
                "progressNote",
                "resumeStepId",
            ] {
                if let Some(value) = input.get(key) {
                    envelope.insert(key.into(), value.clone());
                }
            }
        }
        if from_callee {
            envelope.insert("resumeStepId".into(), self.caller_resume_step()?.into());
        }
        let envelope = Value::Object(envelope);
        if !request::validate_authored_envelope(&envelope) {
            return Err(invalid());
        }
        let now = self.clock.now();
        let b = &self.binding;
        let fence = b.fence.to_string();
        let timestamp = now.to_rfc3339();
        let result = self.store.immediate_transaction(|tx| {
                let valid: bool = tx.connection().query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_execution_admissions d JOIN workflow_execution_owners o ON o.session_id=d.session_id JOIN workflow_session_claims c ON c.session_id=o.session_id AND c.owner=o.owner JOIN work_attempts a ON a.session_id=o.session_id JOIN work_tasks t ON t.id=a.task_id JOIN work_leases l ON l.session_id=a.session_id JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE o.session_id=?1 AND o.owner=?2 AND c.generation=?3 AND c.phase='active' AND a.task_id=?4 AND a.attempt_id=?5 AND t.state='running' AND t.fence=CAST(?6 AS INTEGER) AND l.fence=CAST(?6 AS INTEGER) AND l.state='active' AND l.credential_digest=?7 AND julianday(l.expires_at)>julianday(?8) AND json_extract(e.payload_json,'$.kind')='placement' AND json_extract(e.payload_json,'$.hostId')=?9 AND json_extract(d.admission_json,'$.kind') IN ('workStart','workTakeover') AND json_extract(d.admission_json,'$.taskId')=?4 AND json_extract(d.admission_json,'$.attemptId')=?5 AND json_extract(d.admission_json,'$.hostId')=?9 AND json_extract(d.admission_json,'$.claimGeneration')=?3 AND o.workflow_name=?10 AND json_extract(d.admission_json,'$.workflowEvidence')=json(?11) AND json_extract(d.admission_json,'$.fence')=CAST(?6 AS INTEGER) AND json_extract(d.admission_json,'$.sessionId')=?1 AND (json_extract(d.admission_json,'$.kind')='workTakeover' OR json_extract(d.admission_json,'$.leaseCredentialDigest')=?7) AND a.state='running' AND a.launch_phase='nodeStarted')",
                    params![b.session_id.as_str(), &self.owner, &self.generation, &b.task_id, &b.attempt_id, &fence, &self.credential_digest, &timestamp, &b.host_id, self.workflow.as_str(), &self.evidence], |row| row.get::<_, i64>(0).map(|v| v != 0)
                ).map_err(|_| noko_session::StoreError::InvocationConflict)?;
                if !valid || request.cancel.is_cancelled() { return Err(noko_session::StoreError::InvocationConflict); }
                let id = format!("handover-request-{}", uuid::Uuid::new_v4());
                request::request_authored(tx, RequestInput { request_id: &id, task_id: &b.task_id, reason: "workflow handover requested", immediate: false, target: None, sinks: &[], requested_at: now }, envelope.clone()).map_err(|_| noko_session::StoreError::InvocationConflict)
            }).map_err(|_| invalid())?;
        Ok(NodeOutcome {
            output: serde_json::json!({"status":"handover-requested", "addon":"noko/handover-request", "handover":result.authored_envelope, "requestId":result.request_id, "stepId": step_id.as_str()}),
        })
    }
}
