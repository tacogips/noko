//! Errors returned by parity runners and comparators.

/// A parity harness operation failed.
#[derive(Debug, thiserror::Error)]
pub enum ParityError {
    /// The harness could not read or write evidence.
    #[error("parity I/O error: {0}")]
    Io(#[from] std::io::Error),
    /// The evidence could not be decoded or encoded.
    #[error("parity JSON error: {0}")]
    Json(#[from] serde_json::Error),
    /// A daemon exited before binding an allocated port.
    #[error("{0}")]
    DaemonStartRetry(String),
    /// An invalid parity input was encountered.
    #[error("invalid parity input: {0}")]
    Invalid(String),
}
