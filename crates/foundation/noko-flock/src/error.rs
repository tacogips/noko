use thiserror::Error;

/// Advisory lock mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LockMode {
    Exclusive,
    Shared,
}

/// An advisory lock operation failed.
#[derive(Debug, Error)]
pub enum FlockError {
    #[error("lock operation cancelled")]
    Cancelled,
    #[error("lock would block")]
    WouldBlock,
    #[error("holder token is invalid")]
    InvalidHolder,
    #[error("file locking is unsupported")]
    Unsupported,
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
