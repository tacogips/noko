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
    let Some(authority) = input
        .strip_prefix("https://")
        .and_then(|s| s.split(['/', '?', '#']).next())
    else {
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

fn request(
    method: Method,
    url: &str,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Request<Bytes>, GmailHttpError> {
    require_pinned(url, &headers)?;
    let mut request = Request::builder()
        .method(method)
        .uri(url)
        .body(body)
        .map_err(|_| GmailHttpError::InvalidRequest)?;
    *request.headers_mut() = headers;
    Ok(request)
}

fn require_pinned(url: &str, headers: &HeaderMap) -> Result<(), GmailHttpError> {
    if !pinned_url(url) || headers.contains_key(HOST) {
        return Err(GmailHttpError::InvalidRequest);
    }
    Ok(())
}

/// Uses ephemeral HTTP/1 connections and never follows redirects.
#[derive(Clone)]
pub struct GmailHttpClient {
    request_timeout: Duration,
    #[cfg(any(test, feature = "test-support"))]
    loopback_origin: Option<String>,
}

impl GmailHttpClient {
    #[must_use]
    pub fn new(request_timeout: Duration) -> Self {
        Self {
            request_timeout,
            #[cfg(any(test, feature = "test-support"))]
            loopback_origin: None,
        }
    }

    #[cfg(any(test, feature = "test-support"))]
    pub(crate) fn with_loopback(request_timeout: Duration, origin: &str) -> Self {
        let url = Url::parse(origin).expect("loopback origin");
        assert_eq!(url.scheme(), "http");
        assert_eq!(url.host_str(), Some("127.0.0.1"));
        assert_eq!(url.path(), "/");
        assert!(url.query().is_none() && url.fragment().is_none());
        Self {
            request_timeout,
            loopback_origin: Some(origin.trim_end_matches('/').to_owned()),
        }
    }

    #[cfg(any(test, feature = "test-support"))]
    fn to_loopback(&self, mut request: Request<Bytes>) -> Request<Bytes> {
        if let Some(origin) = &self.loopback_origin {
            let target = request.uri().path_and_query().expect("request target");
            *request.uri_mut() = format!("{origin}{target}").parse().expect("loopback URI");
        }
        request
    }

    /// Read one Gmail response with a strict maximum response body size.
    pub async fn bounded_get(
        &self,
        url: &str,
        headers: HeaderMap,
        limit: u64,
        cancel: &CancellationToken,
    ) -> Result<GmailResponse, GmailHttpError> {
        let request = request(Method::GET, url, headers, Bytes::new())?;
        #[cfg(any(test, feature = "test-support"))]
        let request = self.to_loopback(request);
        self.dispatch_get(request, limit, cancel).await
    }

    async fn dispatch_get(
        &self,
        request: Request<Bytes>,
        limit: u64,
        cancel: &CancellationToken,
    ) -> Result<GmailResponse, GmailHttpError> {
        if cancel.is_cancelled() {
            return Err(GmailHttpError::Cancelled);
        }
        let client = HttpxClient::new(ClientOptions {
            timeout: Some(self.request_timeout),
            redirect: RedirectPolicy::RefuseRedirects,
            ..Default::default()
        });
        let operation = async {
            let response = client
                .execute(request, cancel)
                .await
                .map_err(GmailHttpError::Http)?;
            let status = response.status();
            let headers = response.headers().clone();
            let body = read_body(response, limit)
                .await
                .map_err(GmailHttpError::Http)?;
            Ok(GmailResponse {
                status,
                headers,
                body,
            })
        };
        tokio::select! {
            _ = cancel.cancelled() => Err(GmailHttpError::Cancelled),
            result = tokio::time::timeout(self.request_timeout, operation) => result.unwrap_or_else(|_| Err(GmailHttpError::Cancelled)),
        }
    }

    /// Submit one mutation detached from caller cancellation after admission.
    /// An indeterminate error is never classified as safe to retry without positive evidence.
    pub async fn mutation_once(
        &self,
        request: Request<Bytes>,
        limit: u64,
        cancel: &CancellationToken,
        attempt: usize,
        max_retries: usize,
    ) -> Result<GmailResponse, GmailHttpError> {
        self.mutation_once_inner(request, limit, cancel, attempt, max_retries, false)
            .await
    }

    /// Submit a resumable upload request, allowing the protocol's 308 response.
    pub(crate) async fn upload_once(
        &self,
        request: Request<Bytes>,
        limit: u64,
        cancel: &CancellationToken,
    ) -> Result<GmailResponse, GmailHttpError> {
        self.mutation_once_inner(request, limit, cancel, 0, 0, true)
            .await
    }

    async fn mutation_once_inner(
        &self,
        request: Request<Bytes>,
        limit: u64,
        cancel: &CancellationToken,
        attempt: usize,
        max_retries: usize,
        allow_resume: bool,
    ) -> Result<GmailResponse, GmailHttpError> {
        if !matches!(
            request.method(),
            &Method::POST | &Method::PUT | &Method::PATCH | &Method::DELETE
        ) {
            return Err(GmailHttpError::InvalidRequest);
        }
        require_pinned(&request.uri().to_string(), request.headers())?;
        if cancel.is_cancelled() {
            return Err(GmailHttpError::Cancelled);
        }
        #[cfg(any(test, feature = "test-support"))]
        let request = self.to_loopback(request);
        let deadline = self.request_timeout.min(Duration::from_secs(30));
        let task = tokio::spawn(async move {
            let client = HttpxClient::new(ClientOptions {
                timeout: Some(deadline),
                redirect: RedirectPolicy::RefuseRedirects,
                ..Default::default()
            });
            let detached_cancel = CancellationToken::new();
            let operation = async {
                let response =
                    client
                        .execute(request, &detached_cancel)
                        .await
                        .map_err(|error| {
                            GmailHttpError::Mutation(classify_mutation_error(
                                &error,
                                attempt,
                                max_retries,
                            ))
                        })?;
                if response.status().is_redirection()
                    && !(allow_resume && response.status().as_u16() == 308)
                {
                    return Err(GmailHttpError::Mutation(
                        MutationTransportResult::ProviderApiError,
                    ));
                }
                let status = response.status();
                let headers = response.headers().clone();
                let body = read_body(response, limit).await.map_err(|_| {
                    GmailHttpError::Mutation(MutationTransportResult::OutcomeUnknown)
                })?;
                Ok(GmailResponse {
                    status,
                    headers,
                    body,
                })
            };
            tokio::time::timeout(deadline, operation)
                .await
                .unwrap_or(Err(GmailHttpError::Mutation(
                    MutationTransportResult::OutcomeUnknown,
                )))
        });
        task.await.unwrap_or(Err(GmailHttpError::Mutation(
            MutationTransportResult::OutcomeUnknown,
        )))
    }
}

#[cfg(test)]
#[path = "../tests/support/api_contract.rs"]
mod api_contract;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pins_full_origin_and_rejects_userinfo() {
        for url in [
            "https://gmail.googleapis.com/gmail/v1/users/me/profile",
            "https://gmail.googleapis.com:443/path?q=1",
        ] {
            assert!(pinned_url(url), "{url}");
        }
        for url in [
            "http://gmail.googleapis.com/path",
            "https://gmail.googleapis.com.evil/path",
            "https://gmail.googleapis.com:444/path",
            "https://@gmail.googleapis.com/path",
            "https://gmail.googleapis.com/path#fragment",
            "https://gmail.googleapis.com\\@evil/path",
        ] {
            assert!(!pinned_url(url), "{url}");
        }
    }

    #[tokio::test]
    async fn preadmission_cancellation_does_not_dispatch() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        let client = GmailHttpClient::new(Duration::from_secs(5));
        let mutation = Request::post("https://gmail.googleapis.com/path")
            .body(Bytes::new())
            .unwrap();
        let result = client.mutation_once(mutation, 10, &cancel, 0, 1).await;
        assert!(matches!(result, Err(GmailHttpError::Cancelled)));
        let result = client
            .bounded_get(
                "https://gmail.googleapis.com/path",
                HeaderMap::new(),
                10,
                &cancel,
            )
            .await;
        assert!(matches!(result, Err(GmailHttpError::Cancelled)));
    }

    #[tokio::test]
    async fn mutation_rejects_read_method_and_host_override() {
        let client = GmailHttpClient::new(Duration::from_secs(5));
        let cancel = CancellationToken::new();
        let read = Request::get("https://gmail.googleapis.com/path")
            .body(Bytes::new())
            .unwrap();
        let result = client.mutation_once(read, 10, &cancel, 0, 1).await;
        assert!(matches!(result, Err(GmailHttpError::InvalidRequest)));
        let mutation = Request::post("https://gmail.googleapis.com/path")
            .header(HOST, "evil.example")
            .body(Bytes::new())
            .unwrap();
        let result = client.mutation_once(mutation, 10, &cancel, 0, 1).await;
        assert!(matches!(result, Err(GmailHttpError::InvalidRequest)));
        let mut headers = HeaderMap::new();
        headers.insert(HOST, "evil.example".parse().unwrap());
        let result = client
            .bounded_get("https://gmail.googleapis.com/path", headers, 10, &cancel)
            .await;
        assert!(matches!(result, Err(GmailHttpError::InvalidRequest)));
    }
}
