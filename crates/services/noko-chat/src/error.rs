//! Errors from chat polling and configuration.

/// A documented, non-sensitive platform error code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlatformError {
    InvalidAuth,
    NotAuthed,
    AccountInactive,
    TokenRevoked,
    MissingScope,
    ChannelNotFound,
    NotInChannel,
    IsArchived,
    MsgTooLong,
    NoText,
    RestrictedAction,
    RateLimited,
    TelegramBadRequest,
    TelegramUnauthorized,
    TelegramForbidden,
    TelegramNotFound,
    TelegramConflict,
    TelegramTooManyRequests,
    TelegramInternalServerError,
    Other,
}

impl PlatformError {
    pub(crate) fn from_body(body: &serde_json::Value) -> Self {
        match body.get("error").and_then(serde_json::Value::as_str) {
            Some("invalid_auth") => Self::InvalidAuth,
            Some("not_authed") => Self::NotAuthed,
            Some("account_inactive") => Self::AccountInactive,
            Some("token_revoked") => Self::TokenRevoked,
            Some("missing_scope") => Self::MissingScope,
            Some("channel_not_found") => Self::ChannelNotFound,
            Some("not_in_channel") => Self::NotInChannel,
            Some("is_archived") => Self::IsArchived,
            Some("msg_too_long") => Self::MsgTooLong,
            Some("no_text") => Self::NoText,
            Some("restricted_action") => Self::RestrictedAction,
            Some("ratelimited") => Self::RateLimited,
            _ => match body.get("error_code").and_then(serde_json::Value::as_u64) {
                Some(400) => Self::TelegramBadRequest,
                Some(401) => Self::TelegramUnauthorized,
                Some(403) => Self::TelegramForbidden,
                Some(404) => Self::TelegramNotFound,
                Some(409) => Self::TelegramConflict,
                Some(429) => Self::TelegramTooManyRequests,
                Some(500) => Self::TelegramInternalServerError,
                _ => Self::Other,
            },
        }
    }
}

/// A chat configuration or inbound transport error.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ChatError {
    /// A Discord filter requires an application identifier.
    #[error("Discord self and mention filters require a bot application ID")]
    MissingBotApplicationId,
    /// A Discord channel is not a valid snowflake.
    #[error("invalid Discord channel ID")]
    InvalidChannelId,
    /// The caller supplied an invalid polling cursor.
    #[error("invalid chat cursor")]
    InvalidCursor,
    /// The Telegram bot token has an invalid format.
    #[error("invalid Telegram bot token")]
    InvalidToken,
    /// The platform rejected an inbound request.
    #[error("chat platform error: {0:?}")]
    Platform(PlatformError),
    /// Transport or request failure, sanitized before display.
    #[error("chat transport failure: {0}")]
    Transport(String),
    /// Unsuccessful HTTP response.
    #[error("chat HTTP status {0}")]
    HttpStatus(u16),
    /// The configured base URL is invalid.
    #[error("invalid chat base URL")]
    InvalidBaseUrl,
    /// The platform response did not match the expected format.
    #[error("invalid chat response")]
    InvalidResponse,
}
