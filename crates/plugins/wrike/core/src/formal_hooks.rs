//! Access to the production request builder for formal comparisons.

use bytes::Bytes;
use http::Request;
use serde_json::Value;

use crate::{Secret, Tier, executor::ExecutorError};

/// Builds a request using the same validation and binding as the executor.
pub fn build_request(
    base: &url::Url,
    token: &Secret,
    tier: Tier,
    capability: &str,
    args: &Value,
) -> Result<Request<Bytes>, ExecutorError> {
    crate::executor::build_request(base, token, tier, capability, args)
}
