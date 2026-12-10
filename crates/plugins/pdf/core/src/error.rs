use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    Usage,
    PolicyDenied,
    TierDenied,
    OutputExists,
    PathEscape,
    InvalidPdf,
    Unsupported,
    LimitExceeded,
    Timeout,
    PasswordRequired,
    WrongPassword,
    Io,
    LibraryPanic,
    WorkerFailed,
    Internal,
}

pub const fn kind_name(kind: ErrorKind) -> &'static str {
    match kind {
        ErrorKind::Usage => "usage",
        ErrorKind::PolicyDenied => "policyDenied",
        ErrorKind::TierDenied => "tierDenied",
        ErrorKind::OutputExists => "outputExists",
        ErrorKind::PathEscape => "pathEscape",
        ErrorKind::InvalidPdf => "invalidPdf",
        ErrorKind::Unsupported => "unsupported",
        ErrorKind::LimitExceeded => "limitExceeded",
        ErrorKind::Timeout => "timeout",
        ErrorKind::PasswordRequired => "passwordRequired",
        ErrorKind::WrongPassword => "wrongPassword",
        ErrorKind::Io => "io",
        ErrorKind::LibraryPanic => "libraryPanic",
        ErrorKind::WorkerFailed => "workerFailed",
        ErrorKind::Internal => "internal",
    }
}
pub const fn exit_code(kind: ErrorKind) -> u8 {
    match kind {
        ErrorKind::Usage => 2,
        ErrorKind::PolicyDenied
        | ErrorKind::TierDenied
        | ErrorKind::OutputExists
        | ErrorKind::PathEscape => 3,
        ErrorKind::InvalidPdf | ErrorKind::Unsupported => 4,
        ErrorKind::LimitExceeded | ErrorKind::Timeout => 5,
        ErrorKind::PasswordRequired | ErrorKind::WrongPassword => 6,
        ErrorKind::Io => 7,
        ErrorKind::LibraryPanic | ErrorKind::WorkerFailed | ErrorKind::Internal => 8,
    }
}
#[derive(Debug, Error)]
#[error("{message}")]
pub struct PdfError {
    pub kind: ErrorKind,
    pub message: String,
}
impl PdfError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }
}
impl From<lopdf::Error> for PdfError {
    fn from(err: lopdf::Error) -> Self {
        use lopdf::Error;
        let kind = match err {
            Error::InvalidPassword => ErrorKind::WrongPassword,
            Error::Decryption(
                lopdf::encryption::DecryptionError::UnsupportedEncryption
                | lopdf::encryption::DecryptionError::UnsupportedVersion
                | lopdf::encryption::DecryptionError::UnsupportedRevision,
            ) => ErrorKind::Unsupported,
            Error::Decryption(_) => ErrorKind::WrongPassword,
            Error::Decompress(
                lopdf::DecompressError::MemoryLimitExceeded { .. }
                | lopdf::DecompressError::TooManyFilters { .. },
            ) => ErrorKind::LimitExceeded,
            Error::Unimplemented(_) | Error::UnsupportedSecurityHandler(_) => {
                ErrorKind::Unsupported
            }
            Error::IO(_) => ErrorKind::Io,
            _ => ErrorKind::InvalidPdf,
        };
        Self::new(kind, kind_name(kind))
    }
}
