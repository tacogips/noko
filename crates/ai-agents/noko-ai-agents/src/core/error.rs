use std::path::{Path, PathBuf};
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HomeKeptReason {
    UntrustedSource,
    CoordinationUnavailable,
    LockFailed,
    WriteFailed,
    DurabilityUnconfirmed,
    DestinationConflict,
}

#[derive(Debug, Error)]
pub enum CodexError {
    #[error("isolated home retained at {dir:?}: {reason:?}")]
    HomeKept {
        dir: PathBuf,
        reason: HomeKeptReason,
    },
    #[error("invalid parameters: {0}")]
    InvalidParams(String),
    #[error("authentication file not found: {0:?}")]
    AuthFileNotFound(PathBuf),
    #[error("transport error: {0}")]
    Transport(String),
    #[error("protocol error {code}: {message}")]
    Protocol { code: i64, message: String },
    #[error("session process exited")]
    EphemeralDead,
    #[error("session closed")]
    Closed,
}
#[derive(Debug, Error)]
pub enum AgentError {
    #[error("unsupported protocol version: {0}")]
    UnsupportedProtocolVersion(String),
    #[error("environment was not provided")]
    EnvNotProvided,
    #[error("conflicting environment variables {canonical} and {legacy}")]
    EnvConflict { canonical: String, legacy: String },
    #[error("invalid parameters: {0}")]
    InvalidParams(String),
    #[error("unsupported capability {code}: {message}")]
    UnsupportedCapability { code: i64, message: String },
    #[error("interrupt unsupported")]
    InterruptUnsupported,
    #[error("cancelled")]
    Cancelled,
    #[error("close timed out")]
    CloseTimeout,
    #[error("process error: {0}")]
    Process(String),
    #[error("transport error {code}: {message}")]
    Transport {
        code: i64,
        message: String,
        unknown_outcome: bool,
    },
    #[error(transparent)]
    Codex(#[from] CodexError),
    #[error("protocol error {code}: {message}")]
    Protocol { code: i64, message: String },
    #[error("internal error: {0}")]
    Internal(String),
}
impl AgentError {
    pub fn codex_home_kept(&self) -> Option<(&Path, HomeKeptReason)> {
        match self {
            Self::Codex(CodexError::HomeKept { dir, reason }) => Some((dir.as_path(), *reason)),
            _ => None,
        }
    }
}
