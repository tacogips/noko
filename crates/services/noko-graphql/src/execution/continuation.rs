//! Durable operator input for a suspended execution.
use super::*;
use noko_session::{
    CommunicationId, ExecutionStatus, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
};
use noko_store_sqlite::session::ContinuationAppend;

impl SqliteExecutionProvider {
    pub(super) async fn continue_owned(
        &self,
        principal: &ExecutionPrincipal,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        let payload = input
            .input
            .to_value()
            .into_json()
            .map_err(|_| unavailable())?;
        let resume = ResumeSessionInput {
            workflow_id: input.workflow_id,
            session_id: input.session_id,
            manager_session_id: None,
        };
        if payload.as_object().is_some_and(|object| object.is_empty()) {
            return Ok(self.resume_owned(principal, resume).await?.result);
        }
        if serde_json::to_vec(&payload)
            .map_err(|_| unavailable())?
            .len()
            > 1024 * 1024
        {
            return Err(reject(
                "INVALID_EXECUTION",
                "Continuation input exceeds the size limit",
            ));
        }
        let id = SessionId::new(&resume.session_id).map_err(|_| unavailable())?;
        let lock = self.acquire_lock(id.as_str()).await?;
        let load_store = Arc::clone(&self.store);
        let load_id = id.clone();
        let load_owner = principal.id().to_owned();
        let (lock, loaded) = crate::offload::offload(unavailable, move || {
            let loaded = load_store
                .load_owned_snapshot_with_admission(&load_id, &load_owner)
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?;
            Ok((lock, loaded))
        })
        .await?;
        let snapshot = loaded.snapshot;
        if snapshot.workflow_id.as_str() != resume.workflow_id {
            return Err(unavailable());
        }
        if let Some(answer) = super::terminal::undelivered_input(snapshot.status) {
            return Ok(answer);
        }
        let target = snapshot.current_step_id.as_ref().ok_or_else(unavailable)?;
        let anchor = snapshot
            .executions
            .iter()
            .rev()
            .find(|execution| {
                execution.status == ExecutionStatus::Completed
                    && execution.accepted_output.is_some()
            })
            .ok_or_else(unavailable)?;
        let witness = snapshot
            .metadata
            .get("_nokoRecoveryWitness")
            .ok_or_else(unavailable)?;
        let instance = match witness.get("instance") {
            Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(value)) => Some(value.as_str()),
            _ => return Err(unavailable()),
        };
        let mut trusted = self
            .factory
            .resolve(&loaded.workflow_name, instance)
            .map_err(|_| unavailable())?;
        validate_source_admission(loaded.admission.as_ref(), &trusted)?;
        if let Some(overrides) =
            launch_overrides::recover(&snapshot.metadata, witness, loaded.admission.as_ref())?
        {
            trusted.payloads = overrides
                .apply_payloads(&trusted.payloads)
                .map_err(|_| unavailable())?;
        }
        if witness.get("definition") != Some(&json!(trusted.definition.authored()))
            || witness.get("payloads") != Some(&json!(trusted.payloads))
        {
            return Err(unavailable());
        }
        let context = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let workflow = noko_workflow::validate::DefaultValidator
            .validate_with_payloads(trusted.definition, &trusted.payloads, &context)
            .map_err(|_| unavailable())?;
        let step = workflow
            .steps
            .iter()
            .find(|step| &step.step.id == target)
            .ok_or_else(unavailable)?;
        let owner = principal.owner().map_err(|_| unavailable())?;
        let driver = self
            .admitted_driver(&workflow, &trusted.payloads, &owner)
            .map_err(|_| unavailable())?;
        if !matches!(
            driver.nodes.get(&step.step.node_id),
            Some(DispatchNode::Monitored | DispatchNode::Projection)
        ) {
            return Err(reject(
                "CONTINUATION_UNSUPPORTED",
                "Continuation is unsupported for this route",
            ));
        }
        let digest = noko_runner::runner::rerun::history::commitment(&json!([
            id,
            target,
            anchor.execution_id,
            payload
        ]));
        let message = WorkflowMessage {
            communication_id: CommunicationId::new(format!("continuation-{}", &digest[..32]))
                .map_err(|_| unavailable())?,
            from_step_id: anchor.step_id.clone(),
            to_step_id: target.clone(),
            source_step_execution_id: anchor.execution_id.clone(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: json!({"continuation": payload}),
            created_order: snapshot
                .messages
                .iter()
                .map(|m| m.created_order)
                .max()
                .unwrap_or(0)
                .checked_add(1)
                .ok_or_else(unavailable)?,
            created_at: self.clock.now(),
            transition_condition: None,
        };
        let append_store = Arc::clone(&self.store);
        let append_id = id.clone();
        let append_owner = principal.id().to_owned();
        let (lock, snapshot, result) = crate::offload::offload(unavailable, move || {
            let result = append_store.append_continuation_message(
                &append_id,
                &append_owner,
                &snapshot,
                &message,
            );
            Ok((lock, snapshot, result))
        })
        .await?;
        let appended = match result {
            Ok(result) => result,
            Err(StoreError::InvocationConflict) => {
                return Err(reject(
                    "CONTINUATION_PENDING",
                    "Another continuation is pending",
                ));
            }
            Err(_) => return Err(unavailable()),
        };
        if appended == ContinuationAppend::AlreadyPresent && snapshot.status.is_terminal() {
            return Ok(ControlPlaneResult {
                accepted: true,
                status: "found".into(),
                diagnostics: vec![],
            });
        }
        drop(lock);
        Ok(self.resume_owned(principal, resume).await?.result)
    }
}
