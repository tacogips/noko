//! Mutable workflow registration primitives.

pub(crate) mod consolidation;
pub(crate) mod delete;
mod history;
pub(crate) mod pin_receipt;
mod pinned_exec;
mod registration;
mod replacement;
mod retirement;
pub(crate) mod store;
pub use delete::MutableDeletePhase;
pub use history::HistoryError;
pub use pin_receipt::{PinOperation, PinReceipt};
pub use pinned_exec::PinnedExecutionRoot;
pub use registration::{MutableRegistration, MutableRegistrationPhase};
pub use replacement::MutableReplacePhase;
pub use store::{MutableBundle, MutableError, MutableRegistry};

/// Invalid identifier for a newly registered mutable workflow.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("invalid workflow identifier")]
pub struct InvalidWorkflowId;

/// Enforce the unified ASCII workflow ID grammar before using an ID as a path.
pub fn validate_workflow_id(id: &str) -> Result<(), InvalidWorkflowId> {
    let bytes = id.as_bytes();
    if bytes.is_empty()
        || bytes.len() > 128
        || !bytes[0].is_ascii_alphanumeric()
        || !bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
        || id == ".registry-state"
    {
        return Err(InvalidWorkflowId);
    }
    Ok(())
}
