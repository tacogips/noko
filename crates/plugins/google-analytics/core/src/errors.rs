//! Stable domain error codes and process exits.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ErrorCode {
    ValidationError,
    CapabilityDenied,
    AuthenticationFailed,
    AuthorizationFailed,
    NotFound,
    UpstreamResponseInvalid,
    RateLimited,
    UpstreamUnavailable,
    TransportFailed,
    FileOperationFailed,
    InternalError,
}
impl ErrorCode {
    #[must_use]
    pub const fn code(self) -> &'static str {
        match self {
            Self::ValidationError => "VALIDATION_ERROR",
            Self::CapabilityDenied => "CAPABILITY_DENIED",
            Self::AuthenticationFailed => "AUTHENTICATION_FAILED",
            Self::AuthorizationFailed => "AUTHORIZATION_FAILED",
            Self::NotFound => "NOT_FOUND",
            Self::UpstreamResponseInvalid => "UPSTREAM_RESPONSE_INVALID",
            Self::RateLimited => "RATE_LIMITED",
            Self::UpstreamUnavailable => "UPSTREAM_UNAVAILABLE",
            Self::TransportFailed => "TRANSPORT_FAILED",
            Self::FileOperationFailed => "FILE_OPERATION_FAILED",
            Self::InternalError => "INTERNAL_ERROR",
        }
    }
    #[must_use]
    pub const fn exit_code(self) -> i32 {
        match self {
            Self::ValidationError => 2,
            Self::AuthenticationFailed => 3,
            Self::CapabilityDenied | Self::AuthorizationFailed | Self::NotFound => 4,
            Self::UpstreamResponseInvalid
            | Self::RateLimited
            | Self::UpstreamUnavailable
            | Self::TransportFailed => 5,
            Self::FileOperationFailed => 6,
            Self::InternalError => 70,
        }
    }
}

/// Map a non-success provider response to its domain code.
#[must_use]
pub const fn provider_error(status: u16) -> ErrorCode {
    match status {
        400 | 409 | 422 => ErrorCode::ValidationError,
        401 => ErrorCode::AuthenticationFailed,
        403 => ErrorCode::AuthorizationFailed,
        404 => ErrorCode::NotFound,
        429 => ErrorCode::RateLimited,
        500..=599 => ErrorCode::UpstreamUnavailable,
        _ => ErrorCode::UpstreamResponseInvalid,
    }
}
