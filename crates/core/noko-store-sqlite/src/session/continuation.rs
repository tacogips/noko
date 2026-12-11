//! Atomic persistence of operator continuation messages.
use super::{SqliteStore, load_owned, save};
use noko_session::{
    ExecutionStatus, MessageLifecycleStatus, SessionId, SessionSnapshot, SessionStatus, StoreError,
    WorkflowMessage,
};

/// Result of appending a continuation message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContinuationAppend {
    /// A new message was persisted.
    Appended,
    /// The message identifier was already present.
    AlreadyPresent,
}

impl SqliteStore {
    /// Append a continuation only if the owned snapshot remains unchanged and settled.
    pub fn append_continuation_message(
        &self,
        id: &SessionId,
        owner: &str,
        expected: &SessionSnapshot,
        message: &WorkflowMessage,
    ) -> Result<ContinuationAppend, StoreError> {
        self.immediate_transaction(|tx| {
            let (_, mut snapshot) = load_owned(tx, id, owner)?.ok_or(StoreError::NotFound)?;
            if &snapshot != expected {
                return Err(StoreError::InvocationConflict);
            }
            if let Some(existing) = snapshot
                .messages
                .iter()
                .find(|item| item.communication_id == message.communication_id)
            {
                return if existing.payload == message.payload
                    && existing.from_step_id == message.from_step_id
                    && existing.to_step_id == message.to_step_id
                    && existing.source_step_execution_id == message.source_step_execution_id
                    && existing.delivery_kind == message.delivery_kind
                    && existing.lifecycle_status == message.lifecycle_status
                {
                    Ok(ContinuationAppend::AlreadyPresent)
                } else {
                    Err(StoreError::InvocationConflict)
                };
            }
            crate::attempt_proof::require_settled(tx, id, owner)?;
            if !matches!(
                snapshot.status,
                SessionStatus::Suspended | SessionStatus::Running
            ) || (snapshot.status == SessionStatus::Running
                && snapshot
                    .executions
                    .iter()
                    .any(|execution| execution.status == ExecutionStatus::Running))
            {
                return Err(StoreError::InvocationConflict);
            }
            if snapshot.messages.iter().any(|item| {
                item.communication_id.as_str().starts_with("continuation-")
                    && item.to_step_id == message.to_step_id
                    && item.lifecycle_status == MessageLifecycleStatus::Delivered
                    && snapshot
                        .executions
                        .iter()
                        .rev()
                        .find(|execution| {
                            execution.status == ExecutionStatus::Completed
                                && execution.accepted_output.is_some()
                        })
                        .is_none_or(|anchor| anchor.execution_id == item.source_step_execution_id)
            }) {
                return Err(StoreError::InvocationConflict);
            }
            snapshot.messages.push(message.clone());
            save(tx, &snapshot)?;
            Ok(ContinuationAppend::Appended)
        })
    }
}
