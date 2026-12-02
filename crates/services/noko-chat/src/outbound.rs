//! Chat reply abstraction.
use std::{future::Future, pin::Pin};

/// The result of exactly one outbound attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutboundOutcome {
    /// The service accepted the message.
    Delivered,
    /// The message was rejected or could not be sent.
    Rejected(RejectReason),
    /// The message may have been delivered.
    Uncertain,
}

/// A non-sensitive reason why an outbound message was rejected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RejectReason {
    /// Text exceeded the platform limit.
    TextTooLong,
    /// The reply identifier is invalid for the platform.
    InvalidReplyId,
    /// The platform returned an HTTP error.
    HttpStatus(u16),
    /// The platform rejected the message in its response body.
    Platform(crate::PlatformError),
    /// The destination identifier is invalid.
    InvalidDestination,
    /// The request could not be constructed or dispatched.
    Transport,
}

/// A platform destination and the reply to send there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundReply {
    pub destination: String,
    pub reply_to: Option<String>,
    pub text: String,
}

/// Sends an outbound message with no automatic retries.
pub trait ChatOutbound: Send + Sync {
    fn send<'a>(
        &'a self,
        reply: &'a OutboundReply,
    ) -> Pin<Box<dyn Future<Output = OutboundOutcome> + Send + 'a>>;
}
