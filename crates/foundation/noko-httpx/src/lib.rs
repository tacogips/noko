//! Fail-closed HTTP transport foundation.
pub use bytes;
pub use http;
mod body;
mod client;
mod dispatch;
mod endpoint;
mod error;
mod json_post;
mod observer;
mod redirect;
mod retry_after;
mod ssrf;
mod stage;
pub use body::{read_body, read_body_prefix};
pub use client::{ClientOptions, HttpDoer, HttpxClient};
pub use dispatch::{DispatchFailure, DispatchTracker};
pub use endpoint::{EndpointError, validate_endpoint};
pub use error::{HttpxError, RedirectRefusalReason};
pub use json_post::{JsonPost, JsonResponse};
pub use observer::{Attempt, ErrInfo, Event};
pub use redirect::{
    RedirectDecision, RedirectPolicy, RedirectRequest, RedirectRules, evaluate_redirect,
    keep_headers, strip_redirect_headers,
};
pub use retry_after::{RetryAfterAbove, parse_retry_after};
pub use ssrf::{IpGuard, PublicIpGuard};
pub use stage::{Outcome, Stage, WriteRetryDecision};
