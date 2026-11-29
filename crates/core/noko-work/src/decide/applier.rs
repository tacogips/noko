//! Pure decision admission and task-state projection.
use crate::{
    attempt::Attempt,
    decide::completion::CompletionVerdict,
    enums::TaskState,
    error::ApplicationError,
    records::{Decision, DecisionKind, DecisionProducer},
    task::Task,
};

/// The task state resulting from a validated decision.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecisionApplication {
    pub state: TaskState,
}

/// Validate a decision before returning its projected task state.
pub fn apply_decision(
    decision: &Decision,
    task: &Task,
    attempt: Option<&Attempt>,
    completion: &CompletionVerdict,
) -> Result<DecisionApplication, ApplicationError> {
    if task.state.is_terminal() {
        return Err(ApplicationError::TerminalTask);
    }
    if decision.task_id != task.id
        || attempt.is_some_and(|attempt| attempt.task_id != task.id)
        || decision.attempt_id.as_ref() != attempt.map(|attempt| &attempt.id)
    {
        return Err(ApplicationError::IdentifierMismatch);
    }
    let state = match &decision.kind {
        DecisionKind::Answer { .. } | DecisionKind::Takeover { .. } => {
            return Err(ApplicationError::RequiresHandoverTransaction);
        }
        DecisionKind::Accept => {
            if !matches!(completion, CompletionVerdict::Satisfied)
                && !(decision.producer == DecisionProducer::Human
                    && completion.is_only_human_accept_required())
            {
                return Err(ApplicationError::CompletionUnmet);
            }
            TaskState::Succeeded
        }
        DecisionKind::Start
        | DecisionKind::Resume
        | DecisionKind::Rerun { .. }
        | DecisionKind::Recover { .. } => TaskState::Scheduled,
        DecisionKind::Replan { .. } | DecisionKind::ProposeWorkflowChange { .. } => {
            TaskState::NeedsDecision
        }
        DecisionKind::Wait { .. } | DecisionKind::Handover { .. } => TaskState::Waiting,
        DecisionKind::Reject { .. } | DecisionKind::Stop { .. } => TaskState::Failed,
        DecisionKind::Cancel => TaskState::Cancelled,
    };
    Ok(DecisionApplication { state })
}
