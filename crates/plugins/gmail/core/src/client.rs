//! Origin-pinned transport for Gmail API requests.
use std::time::Duration;

use bytes::Bytes;
use http::{HeaderMap, Method, Request, StatusCode, header::HOST};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, read_body};
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::transport::{MutationTransportResult, classify_mutation_error};

/// A bounded, fully buffered HTTP response.
#[derive(Debug)]
pub struct GmailResponse {
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

/// Errors detected before a request is submitted or while reading a response.
#[derive(Debug, thiserror::Error)]
pub enum GmailHttpError {
    #[error("invalid Gmail API request")]
    InvalidRequest,
    #[error("request cancelled before admission")]
    Cancelled,
    #[error("Gmail API request failed")]
    Http(#[source] HttpxError),
    #[error("mutation failed: {0:?}")]
    Mutation(MutationTransportResult),
}

fn pinned_url(input: &str) -> bool {
    // The URL parser normalizes empty user information, so reject it before parsing.
    let Some(authority) = input.strip_prefix("https://").and_then(|s| s.split(['/', '?', '#']).next()) else {
        return false;
    };
    if authority.contains('@') || authority.contains('\\') {
        return false;
    }
    let Ok(url) = Url::parse(input) else {
        return false;
    };
    url.scheme() == "https"
        && url.host_str() == Some("gmail.googleapis.com")
        && url.port_or_known_default() == Some(443)
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
}

fn request(method: Method, url: &str, headers: HeaderMap, body: Bytes) -> Result<Request<Bytes>, GmailHttpError> {
    if !pinned_url(url) || headers.contains_key(HOST) {
        return Err(GmailHttpError::InvalidRequest);
    }
    let mut request = Request::builder().method(method).uri(url).body(body)
        .map_err(|_| GmailHttpError::InvalidRequest)?;
    *request.headers_mut() = headers;
    Ok(request)
}

async fn collect(response: http::Response<hyper::body::Incoming>, limit: u64) -> Result<GmailResponse, HttpxError> {
    let status = response.status();
    let headers = response.headers().clone();
    let body = read_body(response, limit).await?;
    Ok(GmailResponse { status, headers, body })
}

/// Uses ephemeral HTTP/1 connections and never follows redirects.
#[derive(Clone)]
pub struct GmailHttpClient {
    request_timeout: Duration,
}

impl GmailHttpClient {
    #[must_use]
    pub fn new(request_timeout: Duration) -> Self {
        Self { request_timeout }
    }

    /// Read one Gmail response with a strict maximum response body size.
    pub async fn bounded_get(&self, url: &str, headers: HeaderMap, limit: u64, cancel: &CancellationToken) -> Result<GmailResponse, GmailHttpError> {
        let request = request(Method::GET, url, headers, Bytes::new())?;
        if cancel.is_cancelled() {
            return Err(GmailHttpError::Cancelled);
        }
        let client = HttpxClient::new(ClientOptions {
            timeout: Some(self.request_timeout),
            redirect: RedirectPolicy::RefuseRedirects,
            ..Default::default()
        });
        let operation = async {
            let response = client.execute(request, cancel).await.map_err(GmailHttpError::Http)?;
            collect(response, limit).await.map_err(GmailHttpError::Http)
        };
        tokio::select! {
            _ = cancel.cancelled() => Err(GmailHttpError::Cancelled),
            result = tokio::time::timeout(self.request_timeout, operation) => result.unwrap_or_else(|_| Err(GmailHttpError::Cancelled)),
        }
    }

    /// Submit one mutation detached from caller cancellation after admission.
    /// An indeterminate error is never classified as safe to retry without positive evidence.
    pub async fn mutation_once(&self, method: Method, url: &str, headers: HeaderMap, body: Bytes, limit: u64, cancel: &CancellationToken, attempt: usize, max_retries: usize) -> Result<GmailResponse, GmailHttpError> {
        if !matches!(method, Method::POST | Method::PUT | Method::PATCH | Method::DELETE) {
            return Err(GmailHttpError::InvalidRequest);
        }
        let request = request(method, url, headers, body)?;
        if cancel.is_cancelled() {
            return Err(GmailHttpError::Cancelled);
        }
        let deadline = self.request_timeout.min(Duration::from_secs(30));
        let task = tokio::spawn(async move {
            let client = HttpxClient::new(ClientOptions {
                timeout: Some(deadline),
                redirect: RedirectPolicy::RefuseRedirects,
                ..Default::default()
            });
            let detached_cancel = CancellationToken::new();
            let operation = async {
                let response = client.execute(request, &detached_cancel).await
                    .map_err(|error| GmailHttpError::Mutation(classify_mutation_error(&error, attempt, max_retries)))?;
                if response.status().is_redirection() {
                    return Err(GmailHttpError::Mutation(MutationTransportResult::ProviderApiError));
                }
                collect(response, limit).await
                    .map_err(|_| GmailHttpError::Mutation(MutationTransportResult::OutcomeUnknown))
            };
            tokio::time::timeout(deadline, operation).await
                .unwrap_or(Err(GmailHttpError::Mutation(MutationTransportResult::OutcomeUnknown)))
        });
        task.await.unwrap_or(Err(GmailHttpError::Mutation(MutationTransportResult::OutcomeUnknown)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pins_full_origin_and_rejects_userinfo() {
        for url in ["https://gmail.googleapis.com/gmail/v1/users/me/profile", "https://gmail.googleapis.com:443/path?q=1"] {
            assert!(pinned_url(url), "{url}");
        }
        for url in ["http://gmail.googleapis.com/path", "https://gmail.googleapis.com.evil/path", "https://gmail.googleapis.com:444/path", "https://@gmail.googleapis.com/path", "https://gmail.googleapis.com/path#fragment", "https://gmail.googleapis.com\\@evil/path"] {
            assert!(!pinned_url(url), "{url}");
        }
    }

    #[tokio::test]
    async fn preadmission_cancellation_does_not_dispatch() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        let client = GmailHttpClient::new(Duration::from_secs(5));
        let result = client.mutation_once(Method::POST, "https://gmail.googleapis.com/path", HeaderMap::new(), Bytes::new(), 10, &cancel, 0, 1).await;
        assert!(matches!(result, Err(GmailHttpError::Cancelled)));
        let result = client.bounded_get("https://gmail.googleapis.com/path", HeaderMap::new(), 10, &cancel).await;
        assert!(matches!(result, Err(GmailHttpError::Cancelled)));
    }

    #[tokio::test]
    async fn mutation_rejects_read_method_and_host_override() {
        let client = GmailHttpClient::new(Duration::from_secs(5));
        let cancel = CancellationToken::new();
        let result = client.mutation_once(Method::GET, "https://gmail.googleapis.com/path", HeaderMap::new(), Bytes::new(), 10, &cancel, 0, 1).await;
        assert!(matches!(result, Err(GmailHttpError::InvalidRequest)));
        let mut headers = HeaderMap::new();
        headers.insert(HOST, "evil.example".parse().unwrap());
        let result = client.bounded_get("https://gmail.googleapis.com/path", headers, 10, &cancel).await;
        assert!(matches!(result, Err(GmailHttpError::InvalidRequest)));
    }
}
