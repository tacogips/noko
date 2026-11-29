//! Errors from snapshot loading and backend probes.

/// An error while producing a read-only observation.
#[derive(Debug, thiserror::Error)]
pub enum ObserveError {
    #[error("snapshot limit must be positive")]
    InvalidLimit,
    #[error("snapshot loading failed: {0}")]
    Store(#[from] noko_session::StoreError),
    #[error("empty or duplicate probe backend: {0}")]
    DuplicateProbe(String),
    #[error("no probe registered for backend: {0}")]
    MissingProbe(String),
    #[error("probe failed: {0}")]
    Probe(#[from] ProbeError),
}

/// Failure returned by an activity probe.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct ProbeError(pub String);
