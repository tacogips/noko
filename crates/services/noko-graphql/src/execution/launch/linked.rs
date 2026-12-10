//! Owner-bound linked workflow launches and call anchors.
use super::*;
use noko_session::{
    CommunicationId, ExecutionId, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
};
use noko_workflow::model::{StepId, WorkflowId};

/// Host-supplied lineage for a fresh workflow session.
#[derive(Debug, Clone, Default)]
pub struct LaunchLineage {
    pub session_id: Option<SessionId>,
    pub parent: Option<SessionId>,
}

impl LaunchLineage {
    /// Create a regular root launch.
    pub fn root() -> Self {
        Self::default()
    }
}

impl SqliteExecutionProvider {
    /// Execute a fresh workflow linked to an owned parent session.
    pub async fn execute_linked_workflow(
        &self,
        principal: &ExecutionPrincipal,
        lineage: LaunchLineage,
        input: ExecuteWorkflowInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_with_lineage(
            principal,
            input,
            None,
            controls,
            lineage,
            ExecuteWorkflowOptionsInput::default(),
            false,
        )
        .await
    }

    /// Create an owned, running root session representing a workflow call.
    pub fn open_call_anchor(
        &self,
        principal: &ExecutionPrincipal,
        caller_id: &WorkflowId,
        caller_name: &str,
        target_id: &WorkflowId,
    ) -> Result<SessionId, ExecutionRejection> {
        let _ = principal.owner()?;
        let id = SessionId::new(uuid::Uuid::new_v4().to_string())
            .map_err(|_| reject("EXECUTION_FAILED", "Unable to create session"))?;
        let now = self.clock.now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: caller_id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({"_nokoCallAnchor":{"version":1,"caller":caller_id,"target":target_id}}),
        };
        let generation = uuid::Uuid::new_v4().to_string();
        self.store
            .immediate_transaction(|tx| {
                noko_store_sqlite::attempt_proof::create_claimed_in(
                    tx,
                    &snapshot,
                    principal.id(),
                    caller_name,
                    &json!({}),
                    &generation,
                )
            })
            .map_err(|_| reject("EXECUTION_FAILED", "Unable to create call anchor"))?;
        let mut running = snapshot.clone();
        running.status = SessionStatus::Running;
        let saved = noko_store_sqlite::attempt_proof::save_claimed(
            &self.store,
            &snapshot,
            &running,
            principal.id(),
            &generation,
        );
        if saved.is_err() {
            let _ = noko_store_sqlite::attempt_proof::release_reserved(
                &self.store,
                &id,
                principal.id(),
                &generation,
            );
            return Err(reject("EXECUTION_FAILED", "Unable to start call anchor"));
        }
        noko_store_sqlite::attempt_proof::release_reserved(
            &self.store,
            &id,
            principal.id(),
            &generation,
        )
        .map_err(|_| reject("EXECUTION_FAILED", "Unable to release call anchor"))?;
        Ok(id)
    }

    /// Record the owned child result and finish its call anchor.
    pub fn close_call_anchor(
        &self,
        principal: &ExecutionPrincipal,
        anchor: &SessionId,
        child: &ExecuteWorkflowPayload,
    ) -> Result<(), ExecutionRejection> {
        let _ = principal.owner()?;
        let (name, original) = self
            .store
            .try_load_owned_snapshot(anchor, principal.id())
            .ok()
            .flatten()
            .ok_or_else(|| reject("SESSION_NOT_FOUND", "Session not found"))?;
        let child_id = SessionId::new(child.session_id.clone())
            .map_err(|_| reject("SESSION_NOT_FOUND", "Session not found"))?;
        let (_, child_snapshot) = self
            .store
            .try_load_owned_snapshot(&child_id, principal.id())
            .ok()
            .flatten()
            .ok_or_else(|| reject("SESSION_NOT_FOUND", "Session not found"))?;
        if !child_snapshot.status.is_terminal()
            || child_snapshot.parent_session_id.as_ref() != Some(anchor)
            || original.status != SessionStatus::Running
        {
            return Err(reject("INVALID_EXECUTION", "Invalid call result"));
        }
        let id = uuid::Uuid::new_v4().to_string();
        let step = StepId::new("call-anchor")
            .map_err(|_| reject("EXECUTION_FAILED", "Invalid call anchor"))?;
        let mut next = original.clone();
        next.messages.push(WorkflowMessage { communication_id: CommunicationId::new(id.clone()).map_err(|_| reject("EXECUTION_FAILED", "Invalid call result"))?, from_step_id: step.clone(), to_step_id: step, source_step_execution_id: ExecutionId::new(id).map_err(|_| reject("EXECUTION_FAILED", "Invalid call result"))?, lifecycle_status: MessageLifecycleStatus::Delivered, delivery_kind: MessageDeliveryKind::CrossWorkflow, payload: json!({"_rielaCrossWorkflow":{"workflowId":child_snapshot.workflow_id,"sessionId":child_id,"status":child_snapshot.status},"output":child_snapshot.executions.iter().rev().find_map(|execution| execution.accepted_output.as_ref())}), created_order: 0, created_at: self.clock.now(), transition_condition: None });
        next.status = child_snapshot.status;
        next.updated_at = self.clock.now();
        let generation = uuid::Uuid::new_v4().to_string();
        let admission = json!({});
        noko_store_sqlite::attempt_proof::claim(
            &self.store,
            &original,
            principal.id(),
            &name,
            Some(&admission),
            &generation,
        )
        .map_err(|_| reject("EXECUTION_FAILED", "Unable to claim call anchor"))?;
        let result = noko_store_sqlite::attempt_proof::save_claimed(
            &self.store,
            &original,
            &next,
            principal.id(),
            &generation,
        );
        let released = noko_store_sqlite::attempt_proof::release_reserved(
            &self.store,
            anchor,
            principal.id(),
            &generation,
        );
        result
            .and(released)
            .map_err(|_| reject("EXECUTION_FAILED", "Unable to close call anchor"))
    }
}
