//! Platform-independent types for chat polling and replies.

pub mod discord;
pub mod error;
mod http;
pub mod inbound;
pub mod outbound;
pub mod slack;
pub mod telegram;

pub use error::{ChatError, PlatformError};
pub use inbound::{ChatPoller, DiscordFilters, InboundMessage};
pub use outbound::{ChatOutbound, OutboundOutcome, OutboundReply, RejectReason};

use std::fmt;
use zeroize::Zeroizing;

/// An owned credential which is cleared when dropped and never displayed.
pub struct SecretString(Zeroizing<String>);

impl SecretString {
    /// Takes ownership of a credential supplied by the composition root.
    #[must_use]
    pub fn new(value: String) -> Self {
        Self(Zeroizing::new(value))
    }

    /// Exposes the credential to a transport implementation.
    #[must_use]
    pub fn expose_secret(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for SecretString {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("SecretString([REDACTED])")
    }
}
