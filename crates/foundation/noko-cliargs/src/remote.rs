//! Remote selection validation.

use crate::CliArgsError;

/// Selection of the local target, a named remote, or all remotes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteSelector {
    /// Select the local target.
    Local,
    /// Select a named remote.
    Named(String),
    /// Select all remotes.
    AllRemotes,
}

/// Validate the mutually exclusive remote selection arguments.
pub fn validate_remote_selector(
    remote: Option<&str>,
    all_remotes: bool,
) -> Result<RemoteSelector, CliArgsError> {
    match (remote, all_remotes) {
        (Some(_), true) => Err(CliArgsError::RemoteMutuallyExclusive),
        (None, true) => Ok(RemoteSelector::AllRemotes),
        (None, false) => Ok(RemoteSelector::Local),
        (Some(""), false) => Err(CliArgsError::RemoteEmptyName),
        (Some("*"), false) => Err(CliArgsError::RemoteWildcardRejected),
        (Some(name), false) => Ok(RemoteSelector::Named(name.to_owned())),
    }
}
