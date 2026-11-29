//! Provider-independent error codes and process exit statuses.

/// Stable error category exposed by the X plugin.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum XErrorCode {
    ValidationError,
    AuthMissing,
    AuthInvalid,
    AuthExpired,
    AuthRevoked,
    PermissionDenied,
    ResourceNotFound,
    Conflict,
    RateLimited,
    UpstreamFailure,
    NetworkFailure,
    Unsupported,
    InternalError,
}

impl XErrorCode {
    /// Stable machine-readable error code.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ValidationError => "VALIDATION_ERROR",
            Self::AuthMissing => "AUTH_MISSING",
            Self::AuthInvalid => "AUTH_INVALID",
            Self::AuthExpired => "AUTH_EXPIRED",
            Self::AuthRevoked => "AUTH_REVOKED",
            Self::PermissionDenied => "PERMISSION_DENIED",
            Self::ResourceNotFound => "RESOURCE_NOT_FOUND",
            Self::Conflict => "CONFLICT",
            Self::RateLimited => "RATE_LIMITED",
            Self::UpstreamFailure => "UPSTREAM_FAILURE",
            Self::NetworkFailure => "NETWORK_FAILURE",
            Self::Unsupported => "UNSUPPORTED",
            Self::InternalError => "INTERNAL_ERROR",
        }
    }

    /// Process status corresponding to this category.
    #[must_use]
    pub const fn exit_code(self) -> i32 {
        match self {
            Self::ValidationError => 2,
            Self::AuthMissing => 3,
            Self::AuthInvalid | Self::AuthExpired | Self::AuthRevoked => 4,
            Self::PermissionDenied => 5,
            Self::ResourceNotFound => 6,
            Self::Conflict => 7,
            Self::RateLimited => 8,
            Self::UpstreamFailure | Self::NetworkFailure => 9,
            Self::Unsupported | Self::InternalError => 10,
        }
    }
}

/// Error with an explicit category and a safe diagnostic message.
#[derive(Debug, thiserror::Error)]
#[error("{message}")]
pub struct XError {
    pub code: XErrorCode,
    pub message: String,
}

impl XError {
    #[must_use]
    pub fn new(code: XErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::XErrorCode::*;

    #[test]
    fn maps_all_categories_to_their_exit_codes() {
        let cases = [
            (ValidationError, 2),
            (AuthMissing, 3),
            (AuthInvalid, 4),
            (AuthExpired, 4),
            (AuthRevoked, 4),
            (PermissionDenied, 5),
            (ResourceNotFound, 6),
            (Conflict, 7),
            (RateLimited, 8),
            (UpstreamFailure, 9),
            (NetworkFailure, 9),
            (Unsupported, 10),
            (InternalError, 10),
        ];
        for (code, status) in cases {
            assert_eq!(code.exit_code(), status);
        }
    }
}
