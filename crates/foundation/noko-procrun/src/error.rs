/// Failure to validate, execute, or clean up a subprocess.
#[derive(Debug, thiserror::Error)]
pub enum ProcrunError {
    #[error("invalid command: {0}")]
    InvalidCommand(String),
    #[error("process timed out")]
    Timeout,
    #[error("process cancelled")]
    Cancelled,
    #[error("process ownership lost")]
    OwnershipLost,
    #[error("launch failed: {0}")]
    Launch(#[source] std::io::Error),
    #[error("process I/O failed: {0}")]
    Io(#[source] std::io::Error),
    #[error("process cleanup failed: {0}")]
    Cleanup(String),
    #[error("process execution is unsupported")]
    Unsupported,
}
