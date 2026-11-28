//! Errors returned by the HTTP foundation.
use crate::DispatchFailure;
use std::net::IpAddr;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RedirectRefusalReason {
    Insecure,
    UserInfo,
    HopLimit,
    HostNotAllowed,
    DifferentOrigin,
    BodyReplay,
    InvalidTarget,
}
#[derive(Debug, thiserror::Error)]
pub enum HttpxError {
    #[error("response body exceeds {limit} bytes")]
    BodyTooLarge { limit: u64 },
    #[error("redirect refused: {reason:?}")]
    RedirectRefused { reason: RedirectRefusalReason },
    #[error("IP address blocked: {ip}")]
    SsrfBlocked { ip: IpAddr },
    #[error("request cancelled")]
    Cancelled,
    #[error("transport failed: {failure:?}")]
    Transport {
        failure: DispatchFailure,
        #[source]
        source: Box<dyn std::error::Error + Send + Sync>,
    },
    #[error("response body failed: {0}")]
    Body(#[source] Box<dyn std::error::Error + Send + Sync>),
}
