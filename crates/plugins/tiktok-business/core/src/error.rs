//! Stable error categories and CLI exit codes.
#[derive(Debug, thiserror::Error)]
pub enum TikTokError {
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("invalid configuration: {0}")]
    InvalidConfiguration(String),
    #[error("unauthorized operation: {0}")]
    UnauthorizedOperation(String),
    #[error("missing credential")]
    MissingCredential,
    #[error("transport failure: {0}")]
    TransportFailure(String),
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
    #[error("response too large")]
    ResponseTooLarge,
    #[error("invalid response: {0}")]
    InvalidResponse(String),
    #[error("provider failure: {message} (request_id: {request_id})")]
    ProviderFailure { message: String, request_id: String },
}
impl TikTokError {
    #[must_use]
    pub const fn exit_code(&self) -> i32 {
        match self {
            Self::Redaction(_)
            | Self::InvalidArgument(_)
            | Self::InvalidConfiguration(_)
            | Self::UnauthorizedOperation(_) => 2,
            Self::MissingCredential => 3,
            _ => 4,
        }
    }
}
