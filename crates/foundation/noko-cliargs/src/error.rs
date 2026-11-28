//! Errors produced by the shared argument primitives.

/// An invalid argument or selector.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CliArgsError {
    /// A flag requires an argument that was not supplied.
    #[error("missing value")]
    MissingValue,
    /// A separate value begins with a dash.
    #[error("value begins with a dash: {0}")]
    LeadingDashValue(String),
    /// Both remote selection modes were requested.
    #[error("remote and all-remotes are mutually exclusive")]
    RemoteMutuallyExclusive,
    /// A remote name is empty.
    #[error("remote name cannot be empty")]
    RemoteEmptyName,
    /// A wildcard is not a remote name.
    #[error("wildcard remote name is not allowed")]
    RemoteWildcardRejected,
    /// An output format is not recognized.
    #[error("invalid output format: {0}")]
    InvalidOutputFormat(String),
    /// A scope is not recognized.
    #[error("invalid scope: {0}")]
    InvalidScope(String),
}
