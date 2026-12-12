//! Bounded HTTP transport with redirects disabled.
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Request, StatusCode};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, IpGuard, Outcome, PublicIpGuard,
    RedirectPolicy,
};
use std::{net::IpAddr, sync::Arc, time::Duration};
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

use crate::MAX_TRANSFER_BYTES;

/// Default bound on one request, from connection to the last body byte.
pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(60);

/// A malformed or oversized provider request.
#[derive(Debug, thiserror::Error)]
#[error("invalid Notion request")]
pub struct RequestError;

/// Construct an authenticated request pinned to the Notion API origin.
pub fn notion_request(
    method: http::Method,
    relative_path: &str,
    body: Option<&serde_json::Value>,
    token: &str,
) -> Result<Request<Bytes>, RequestError> {
    if relative_path.is_empty()
        || relative_path.starts_with('/')
        || relative_path.contains('#')
        || relative_path.contains('\\')
        || relative_path
            .split('/')
            .any(|part| part == ".." || part == ".")
    {
        return Err(RequestError);
    }
    let base = url::Url::parse(crate::BASE_URL).map_err(|_| RequestError)?;
    let url = base.join(relative_path).map_err(|_| RequestError)?;
    if url.scheme() != "https"
        || url.host_str() != Some("api.notion.com")
        || !url.path().starts_with("/v1/")
        || url.fragment().is_some()
    {
        return Err(RequestError);
    }
    let bytes = body
        .map(|value| {
            let mut value = value.clone();
            value.sort_all_objects();
            serde_json::to_vec(&value)
        })
        .transpose()
        .map_err(|_| RequestError)?
        .unwrap_or_default();
    if bytes.len() > crate::MAX_JSON_BODY || token.is_empty() {
        return Err(RequestError);
    }
    let mut authorization =
        HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| RequestError)?;
    authorization.set_sensitive(true);
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, authorization)
        .header("Notion-Version", crate::NOTION_VERSION)
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(Bytes::from(bytes))
        .map_err(|_| RequestError)
}

/// An HTTP response, with its bounded body retained for provider classification.
pub struct Response {
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

/// Transport failure and the best proven effect outcome.
#[derive(Debug, thiserror::Error)]
#[error("Notion transport failed: {source}")]
pub struct TransportError {
    pub outcome: Outcome,
    #[source]
    pub source: HttpxError,
}

struct LoopbackIpGuard;
impl IpGuard for LoopbackIpGuard {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError> {
        if ip.is_loopback() {
            Ok(())
        } else {
            Err(HttpxError::SsrfBlocked { ip })
        }
    }
}

/// A transport whose redirect policy and destination guard cannot be relaxed
/// by callers.
pub struct Transport {
    client: HttpxClient,
    timeout: Duration,
}

impl Default for Transport {
    fn default() -> Self {
        Self::new()
    }
}

impl Transport {
    /// Connect only to publicly routable addresses.
    #[must_use]
    pub fn new() -> Self {
        Self::guarded(Arc::new(PublicIpGuard), DEFAULT_REQUEST_TIMEOUT)
    }

    /// Connect only to loopback addresses, for local fixtures.
    #[must_use]
    pub fn loopback_fixture() -> Self {
        Self::guarded(Arc::new(LoopbackIpGuard), DEFAULT_REQUEST_TIMEOUT)
    }

    /// Replace the bound on one request.
    #[must_use]
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    fn guarded(guard: Arc<dyn IpGuard>, timeout: Duration) -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ip_guard: Some(guard),
                ..ClientOptions::default()
            }),
            timeout,
        }
    }

    /// Send a request once and read at most the requested limit, capped at 20 MiB.
    pub async fn execute(
        &self,
        request: Request<Bytes>,
        cancel: &CancellationToken,
        max_body: usize,
    ) -> Result<Response, TransportError> {
        // One deadline covers both the response head and its body. A request
        // that reaches it may have taken effect.
        let deadline = Instant::now() + self.timeout;
        let response = timeout_at(deadline, self.client.execute(request, cancel))
            .await
            .map_err(|_| timed_out())?
            .map_err(|source| {
                let outcome = match &source {
                    HttpxError::Transport { failure, .. } => failure.outcome(),
                    HttpxError::SsrfBlocked { .. } => Outcome::NotDispatched,
                    _ => Outcome::Unknown,
                };
                TransportError { outcome, source }
            })?;
        let status = response.status();
        let headers = response.headers().clone();
        let limit = max_body.min(MAX_TRANSFER_BYTES) as u64;
        let body = timeout_at(deadline, noko_httpx::read_body(response, limit))
            .await
            .map_err(|_| timed_out())?
            .map_err(|source| TransportError {
                outcome: Outcome::Unknown,
                source,
            })?;
        Ok(Response {
            status,
            headers,
            body,
        })
    }
}

fn timed_out() -> TransportError {
    TransportError {
        outcome: Outcome::Unknown,
        source: HttpxError::Body(Box::new(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "request timed out",
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    #[test]
    fn request_is_pinned_to_api_origin() {
        assert!(notion_request(http::Method::GET, "pages/id", None, "token").is_ok());
        for path in [
            "https://example.com/v1/pages/id",
            "../other",
            "/v1/pages/id",
            "pages/../../other",
            "//example.com",
        ] {
            assert!(notion_request(http::Method::GET, path, None, "token").is_err());
        }
    }

    #[tokio::test]
    async fn caps_response_body_and_exposes_rejection_status() {
        let server = MockServer::start().await;
        Mock::given(path("/large"))
            .respond_with(ResponseTemplate::new(200).set_body_string("12345"))
            .mount(&server)
            .await;
        Mock::given(path("/limited"))
            .respond_with(ResponseTemplate::new(429).insert_header("Retry-After", "30"))
            .mount(&server)
            .await;
        let request = Request::get(format!("{}/large", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let error = match Transport::loopback_fixture()
            .execute(request, &CancellationToken::new(), 4)
            .await
        {
            Err(error) => error,
            Ok(_) => panic!("oversized body accepted"),
        };
        assert!(matches!(error.source, HttpxError::BodyTooLarge { .. }));
        let request = Request::get(format!("{}/limited", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let response = Transport::loopback_fixture()
            .execute(request, &CancellationToken::new(), 100)
            .await
            .unwrap();
        let status = response.status.as_u16();
        let result = crate::classify_notion_failure(Some(Outcome::Rejected), Some(status), None);
        assert!(result.retryable);
        assert_eq!(
            crate::retry_after_seconds(response.headers["Retry-After"].to_str().unwrap()),
            Some(30)
        );
    }

    #[tokio::test]
    async fn returns_redirect_without_following_it() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/start"))
            .respond_with(ResponseTemplate::new(302).insert_header("Location", "/target"))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/target"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let request = Request::get(format!("{}/start", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let result = Transport::loopback_fixture()
            .execute(request, &CancellationToken::new(), 100)
            .await
            .unwrap();
        assert_eq!(result.status, StatusCode::FOUND);
    }

    #[test]
    fn authorization_is_marked_sensitive() {
        let request = notion_request(http::Method::GET, "pages/id", None, "token-value").unwrap();
        assert!(request.headers()[http::header::AUTHORIZATION].is_sensitive());
        assert!(!format!("{request:?}").contains("token-value"));
        assert!(notion_request(http::Method::GET, "pages/id", None, "bad\ntoken").is_err());
    }

    #[tokio::test]
    async fn default_transport_refuses_non_public_destinations() {
        let server = MockServer::start().await;
        let request = Request::get(format!("{}/private", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let Err(error) = Transport::new()
            .execute(request, &CancellationToken::new(), 16)
            .await
        else {
            panic!("loopback destination accepted");
        };
        assert!(matches!(error.source, HttpxError::SsrfBlocked { .. }));
        assert_eq!(error.outcome, Outcome::NotDispatched);
        assert!(server.received_requests().await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn stalled_response_times_out_with_unknown_outcome() {
        let server = MockServer::start().await;
        Mock::given(path("/slow"))
            .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(30)))
            .mount(&server)
            .await;
        let request = Request::get(format!("{}/slow", server.uri()))
            .body(Bytes::new())
            .unwrap();
        let Err(error) = Transport::loopback_fixture()
            .with_timeout(Duration::from_millis(100))
            .execute(request, &CancellationToken::new(), 16)
            .await
        else {
            panic!("stalled response accepted");
        };
        assert!(matches!(error.source, HttpxError::Body(_)));
        assert_eq!(error.outcome, Outcome::Unknown);
    }
}
