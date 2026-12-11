//! Errors raised by event processing.
#[derive(Debug, thiserror::Error)]
pub enum EventError {
    #[error("filesystem: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("serialization: {0}")]
    Json(#[from] serde_json::Error),
    #[error("I/O: {0}")]
    Io(#[from] std::io::Error),
    #[error("{0}")]
    Invalid(String),
}
