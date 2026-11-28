#[derive(Debug, thiserror::Error)]
pub enum OAuthError {
    #[error("browser unavailable")]
    BrowserUnavailable,
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("entropy error: {0}")]
    Entropy(String),
    #[error("transport error: {0}")]
    Transport(String),
    #[error("redirect refused")]
    RedirectRefused,
    #[error("response too large")]
    ResponseTooLarge,
    #[error("cancelled")]
    Cancelled,
    #[error("I/O error: {0}")]
    Io(String),
}
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum RequestError {
    #[error("malformed request line")]
    MalformedRequestLine,
    #[error("unsupported method")]
    UnsupportedMethod,
    #[error("unsupported version")]
    UnsupportedVersion,
    #[error("invalid target")]
    InvalidTarget,
    #[error("malformed percent encoding")]
    MalformedPercentEncoding,
    #[error("invalid UTF-8")]
    InvalidUtf8,
    #[error("request head too large")]
    HeadTooLarge,
    #[error("incomplete request head")]
    IncompleteHead,
    #[error("I/O error: {0}")]
    Io(String),
}
