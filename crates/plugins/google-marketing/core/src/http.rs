//! Single-shot HTTP calls with redirects disabled.
use bytes::Bytes;
use http::{Request, StatusCode};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use tokio_util::sync::CancellationToken;

/// HTTP client with no automatic retries and redirects disabled.
#[must_use]
pub fn single_shot_client() -> HttpxClient {
    HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    })
}

/// Result of a bounded HTTP response.
pub struct Response {
    pub status: StatusCode,
    pub body: Vec<u8>,
}

/// Dispatch a request exactly once and read a bounded response.
pub async fn execute(
    client: &dyn HttpDoer,
    request: Request<Bytes>,
    cancel: &CancellationToken,
    limit: u64,
) -> Result<Response, noko_httpx::HttpxError> {
    let response = client.execute(request, cancel).await?;
    let status = response.status();
    let body = noko_httpx::read_body(response, limit).await?;
    Ok(Response { status, body })
}
