//! Runner-owned Git finalization records. Receipts are private side-channel data.
use crate::{ExecutionId, SessionId, SessionSnapshot};
use serde::{Deserialize, Serialize};

/// Authorized Git operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GitRoute {
    Commit,
    Push,
    Publish,
}
impl GitRoute {
    /// Stable storage representation.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Commit => "commit",
            Self::Push => "push",
            Self::Publish => "publish",
        }
    }
}
/// Exact execution and capability selected by the trusted host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitAttemptRequest {
    pub session_id: SessionId,
    pub execution_id: ExecutionId,
    pub workflow_id: String,
    pub step_id: String,
    pub node_id: String,
    pub route: GitRoute,
    pub capability_digest: String,
}
/// Durable authorization returned by staging or re-entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitAttemptRecord {
    pub binding: GitAttemptRequest,
    pub chain_id: String,
    pub ordinal: u32,
    pub predecessors: Vec<ExecutionId>,
    /// Private, store-authenticated Commit delivery for a transport attempt.
    pub commit_predecessor: Option<GitCommitPredecessorReceipt>,
}
/// Private evidence of a Git effect. Never place this in plugin output.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitFinalizationReceipt {
    pub route: GitRoute,
    pub journal_key: String,
    pub journal_digest: String,
    pub operation_token: String,
    pub candidate: String,
    pub branch: String,
    pub remote_ref: Option<String>,
    pub already_committed: bool,
    /// Original execution named by a recovered predecessor journal, when known.
    pub binding_execution_id: Option<ExecutionId>,
}
/// Authenticated outcome of an attempted operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GitDisposition {
    Committed {
        receipt: GitFinalizationReceipt,
    },
    Replayed {
        receipt: GitFinalizationReceipt,
        from: ExecutionId,
    },
    NoEffect,
    StoppedUnknown,
    Ambiguous,
}
/// Public output and private finalization evidence travel separately.
#[derive(Debug, Clone, PartialEq)]
pub struct GitFinalizeOutcome {
    pub output: serde_json::Value,
    pub disposition: GitDisposition,
}
/// Fail-closed storage decisions.
#[derive(Debug, thiserror::Error)]
pub enum GitLineageError {
    #[error("Git lineage unsupported")]
    Unsupported,
    #[error("Git lineage unresolved")]
    Unresolved,
    #[error("Git lineage ambiguous")]
    Ambiguous,
    #[error("Git capability drift")]
    CapabilityDrift,
    #[error("Git invocation conflict")]
    InvocationConflict,
    #[error(transparent)]
    Store(#[from] crate::StoreError),
}
/// Owner-bound durable Git authority; non-durable implementations fail closed.
pub trait GitFinalizationStore: Send + Sync {
    fn stage_git_attempt(
        &self,
        _request: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        Err(GitLineageError::Unsupported)
    }
    fn git_attempt_for_reentry(
        &self,
        _request: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        Err(GitLineageError::Unsupported)
    }
    fn settle_git_attempt(
        &self,
        _record: &GitAttemptRecord,
        _expected: &SessionSnapshot,
        _next: &SessionSnapshot,
        _disposition: &GitDisposition,
    ) -> Result<(), GitLineageError> {
        Err(GitLineageError::Unsupported)
    }
    /// Read a uniquely delivered, settled Commit predecessor for the active transport.
    fn git_commit_predecessor_receipt(
        &self,
        _request: &GitCommitPredecessorRequest,
    ) -> Result<Option<GitCommitPredecessorReceipt>, GitLineageError> {
        Err(GitLineageError::Unsupported)
    }
    fn git_finalization_receipts(
        &self,
        _session: &SessionId,
    ) -> Result<Vec<GitFinalizationReceipt>, GitLineageError> {
        Err(GitLineageError::Unsupported)
    }
}

/// Exact active transport and the direct Commit delivery whose settlement is requested.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitCommitPredecessorRequest {
    pub transport: GitAttemptRequest,
    /// Active claim generation, or None for a legacy unclaimed session.
    pub claim_generation: Option<String>,
    pub commit_step_id: String,
    pub commit_node_id: String,
    pub commit_execution_id: ExecutionId,
    pub communication_id: crate::CommunicationId,
}

/// A private receipt paired with the execution that settled it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GitCommitPredecessorReceipt {
    pub settlement_execution_id: ExecutionId,
    pub settlement_step_id: String,
    pub receipt: GitFinalizationReceipt,
}
