//! Authentication configuration errors.

/// A Google authentication configuration is invalid.
#[derive(Debug, thiserror::Error)]
#[error("Authentication configuration failed")]
pub struct ConfigError;

/// A callback was invalid or the listener failed.
#[derive(Debug, thiserror::Error)]
pub enum CallbackError {
    #[error("Invalid authentication callback")]
    Invalid,
    #[error("Too many invalid authentication callbacks")]
    TooManyProbes,
    #[error("Authentication callback listener failed")]
    Listener(#[source] noko_oauth::OAuthError),
}

/// Authentication or authenticated HTTP request failed.
#[derive(Debug, thiserror::Error)]
pub enum AuthError {
    #[error("Authentication cancelled")]
    Cancelled,
    #[error("Authentication required")]
    AuthRequired,
    #[error("Request outcome is unknown")]
    UnknownOutcome,
    #[error("Redirect refused")]
    RedirectRefused,
    #[error("Authentication transport failed")]
    Transport(#[source] noko_httpx::HttpxError),
    #[error("Authentication configuration failed")]
    Config,
}
