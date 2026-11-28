//! Validation errors for routine configuration.

/// An invalid routine setting.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum RoutineError {
    /// An unknown overlap policy.
    #[error("invalid overlap policy: {0}")]
    InvalidPolicy(String),
    /// A queue limit outside the supported range.
    #[error("invalid maximum queued runs: {0}")]
    InvalidMaxQueuedRuns(i64),
    /// A concurrency limit outside the supported range.
    #[error("invalid maximum concurrent runs: {0}")]
    InvalidMaxConcurrentRuns(i64),
    /// A filter limit outside the supported range.
    #[error("invalid routine filter limit: {0}")]
    InvalidLimit(u32),
}
