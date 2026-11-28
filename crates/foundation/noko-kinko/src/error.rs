use noko_procrun::ProcrunError;

#[derive(Debug, thiserror::Error)]
pub enum KinkoError {
    #[error("secret not found")]
    NotFound,
    #[error("kinko is not installed")]
    NotInstalled,
    #[error("vault is locked")]
    Locked,
    #[error("permission denied")]
    PermissionDenied,
    #[error("vault unavailable: {0}")]
    Unavailable(String),
    #[error("invalid key or scope")]
    InvalidKey,
    #[error("invalid value")]
    InvalidValue,
    #[error("output limit exceeded")]
    OutputLimitExceeded,
    #[error("kinko exited with code {exit_code}: {stderr}")]
    CommandFailed { exit_code: i32, stderr: String },
    #[error(transparent)]
    Process(#[from] ProcrunError),
}
