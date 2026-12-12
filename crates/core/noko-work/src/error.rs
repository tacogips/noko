//! Errors reported by the work runtime.

/// Failures when validating or storing work records.
#[derive(Debug, thiserror::Error)]
pub enum WorkStoreError {
    #[error("work store backend: {0}")]
    Backend(String),
    #[error("incompatible schema generation {found}, expected {expected} at {path:?}")]
    IncompatibleSchemaGeneration {
        found: i64,
        expected: i64,
        path: std::path::PathBuf,
    },
    #[error("stale inactivity observation")]
    StaleInactivityObservation,
    #[error("cancellation pending")]
    CancellationPending,
    #[error("launch token invalid")]
    LaunchTokenInvalid,
    #[error("version conflict")]
    VersionConflict,
    #[error("live attempt exists")]
    LiveAttemptExists,
    #[error("unanswered questions")]
    UnansweredQuestions,
    #[error("checkpoint failed")]
    CheckpointFailed,
    #[error("handover digest mismatch")]
    HandoverDigestMismatch,
    #[error("invalid answer schema: {0}")]
    InvalidAnswerSchema(String),
    #[error("unsupported answer schema keyword: {0}")]
    UnsupportedAnswerSchemaKeyword(String),
    #[error("handover answer must be an object")]
    AnswerMustBeObject,
    #[error("answer does not satisfy schema: {0}")]
    AnswerSchemaRejected(String),
}

/// Wrap any displayable store failure as a backend error.
pub(crate) fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}

/// Workspace runtime failure.
#[derive(Debug, thiserror::Error)]
#[error("workspace operation failed: {0}")]
pub struct WorkError(pub String);

/// Failure applying a decision to its task.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ApplicationError {
    #[error("task is terminal")]
    TerminalTask,
    #[error("decision does not match task or attempt")]
    IdentifierMismatch,
    #[error("handover decision requires a store transaction")]
    RequiresHandoverTransaction,
    #[error("completion requirements are unmet")]
    CompletionUnmet,
}
