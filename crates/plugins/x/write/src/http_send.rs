//! Shared HTTP send path for the X write endpoints.

use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

/// Largest response body read from X, in bytes.
pub(crate) const MAX_RESPONSE_BYTES: u64 = 1024 * 1024;

/// Maps a non-success HTTP status to its error code.
pub(crate) fn status_error(status: u16) -> XErrorCode {
    match status {
        401 => XErrorCode::AuthInvalid,
        403 => XErrorCode::PermissionDenied,
        404 => XErrorCode::ResourceNotFound,
        409 => XErrorCode::Conflict,
        429 => XErrorCode::RateLimited,
        _ => XErrorCode::UpstreamFailure,
    }
}

/// Whether the whole exchange is also bounded by an outer deadline.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum OuterTimeout {
    /// Wrap send, status mapping and body read in `tokio::time::timeout`.
    Enforced,
    /// Rely only on the client's own timeouts.
    ClientOnly,
}

/// Sends `request` without following redirects and returns the body of a success response.
pub(crate) async fn send_for_body(
    request: http::Request<Bytes>,
    timeout: Duration,
    outer: OuterTimeout,
) -> Result<Vec<u8>, XErrorCode> {
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(timeout),
        header_timeout: Some(timeout),
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let operation = async {
        let response = client
            .execute(request, &CancellationToken::new())
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?;
        let status = response.status();
        if !status.is_success() {
            return Err(status_error(status.as_u16()));
        }
        read_body(response, MAX_RESPONSE_BYTES)
            .await
            .map_err(|_| XErrorCode::UpstreamFailure)
    };
    match outer {
        OuterTimeout::Enforced => tokio::time::timeout(timeout, operation)
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?,
        OuterTimeout::ClientOnly => operation.await,
    }
}

/// Parses a response body as JSON, treating an empty body as `{}`.
pub(crate) fn json_or_empty(bytes: &[u8]) -> Result<Value, XErrorCode> {
    if bytes.is_empty() {
        Ok(json!({}))
    } else {
        serde_json::from_slice(bytes).map_err(|_| XErrorCode::UpstreamFailure)
    }
}

/// Sends `request` and parses the success body as JSON, treating an empty body as `{}`.
pub(crate) async fn send_json(
    request: http::Request<Bytes>,
    timeout: Duration,
) -> Result<Value, XErrorCode> {
    let bytes = send_for_body(request, timeout, OuterTimeout::Enforced).await?;
    json_or_empty(&bytes)
}
