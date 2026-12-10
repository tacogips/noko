//! Bounded JSON POST requests.
use crate::{DispatchTracker, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, read_body};
use bytes::Bytes;
use http::{
    Request,
    header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderValue},
};
use std::fmt;
use tokio_util::sync::CancellationToken;
use url::Url;

/// A JSON request with an optional bearer credential.
pub struct JsonPost<'a> {
    pub url: &'a Url,
    pub bearer: Option<&'a str>,
    pub body: Vec<u8>,
    pub max_response_bytes: u64,
}

impl fmt::Debug for JsonPost<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("JsonPost")
            .field("url", &self.url)
            .field("bearer", &self.bearer.map(|_| "[REDACTED]"))
            .field("body", &self.body)
            .field("max_response_bytes", &self.max_response_bytes)
            .finish()
    }
}

/// Status and bounded response body from a JSON POST.
#[derive(Debug)]
pub struct JsonResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

fn invalid_request(error: impl std::error::Error + Send + Sync + 'static) -> HttpxError {
    HttpxError::Transport {
        failure: DispatchTracker::default().classify(None, None),
        source: Box::new(error),
    }
}

impl HttpxClient {
    /// Send a JSON POST and read its response under the given size limit.
    pub async fn post_json(
        &self,
        request: JsonPost<'_>,
        cancel: &CancellationToken,
    ) -> Result<JsonResponse, HttpxError> {
        let deadline = self
            .options
            .timeout
            .map(|duration| tokio::time::Instant::now() + duration);
        let mut outgoing = Request::post(request.url.as_str())
            .header(CONTENT_TYPE, "application/json")
            .header(ACCEPT, "application/json")
            .body(Bytes::from(request.body))
            .map_err(invalid_request)?;
        if let Some(bearer) = request.bearer {
            let mut value =
                HeaderValue::from_str(&format!("Bearer {bearer}")).map_err(invalid_request)?;
            value.set_sensitive(true);
            outgoing.headers_mut().insert(AUTHORIZATION, value);
        }
        let mut options = self.options.clone();
        options.redirect = RedirectPolicy::RefuseRedirects;
        let response = HttpxClient::new(options).execute(outgoing, cancel).await?;
        let status = response.status().as_u16();
        let body_read = read_body(response, request.max_response_bytes);
        let body = tokio::select! {
            _ = cancel.cancelled() => return Err(HttpxError::Cancelled),
            result = async {
                match deadline {
                    Some(deadline) => tokio::time::timeout_at(deadline, body_read).await
                        .map_err(|_| invalid_request(std::io::Error::new(std::io::ErrorKind::TimedOut, "request timed out")))?,
                    None => body_read.await,
                }
            } => result?,
        };
        Ok(JsonResponse { status, body })
    }
}
