//! Shared bounded Gmail API calls and mutation retry handling.
#[path = "upload.rs"]
mod upload;
use std::{fmt, time::Duration};

use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, header};
use noko_httpx::Stage;
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use url::Url;
use zeroize::Zeroizing;

use crate::{
    MutationDecision, MutationFailure, TransportCause,
    client::{GmailHttpClient, GmailHttpError, GmailResponse},
    mutation_retry_decision,
    transport::MutationTransportResult,
};

const RESPONSE_LIMIT: u64 = 32 * 1024 * 1024;
const API_BASE: &str = "https://gmail.googleapis.com/gmail/v1/users/me/";

/// A sanitized error suitable for returning to callers.
#[derive(Debug, thiserror::Error)]
pub enum GmailCallError {
    #[error("INVALID_ARGUMENT")]
    InvalidArgument,
    #[error("SYSTEM_LABEL")]
    SystemLabel,
    #[error("MUTATION_OUTCOME_UNKNOWN")]
    MutationOutcomeUnknown,
    #[error("Gmail API request failed")]
    RequestFailed,
    #[error("Gmail API returned HTTP {0}")]
    HttpStatus(u16),
    #[error("Gmail API returned invalid JSON")]
    InvalidJson,
}

impl GmailCallError {
    /// Exit code associated with the error class.
    #[must_use]
    pub const fn exit_code(&self) -> u8 {
        match self {
            Self::InvalidArgument | Self::SystemLabel => 2,
            _ => 5,
        }
    }
}

/// A validated Gmail API route built from individual path segments.
#[derive(Debug, Clone)]
pub struct GmailPath {
    segments: Vec<String>,
    upload: bool,
    query: Vec<(String, String)>,
}

impl GmailPath {
    /// Start a route with a validated segment.
    pub fn new(segment: &str) -> Result<Self, GmailCallError> {
        Self {
            segments: Vec::new(),
            upload: false,
            query: Vec::new(),
        }
        .segment(segment)
    }

    /// Append a segment; identifiers and static route components share the safe alphabet.
    pub fn segment(mut self, segment: &str) -> Result<Self, GmailCallError> {
        if segment.is_empty()
            || !segment
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(GmailCallError::InvalidArgument);
        }
        self.segments.push(segment.to_owned());
        Ok(self)
    }

    /// Select the Gmail media upload endpoint.
    #[must_use]
    pub fn upload(mut self) -> Self {
        self.upload = true;
        self
    }

    /// Add a query parameter to the route.
    #[must_use]
    pub fn query(mut self, key: &str, value: &str) -> Self {
        self.query.push((key.to_owned(), value.to_owned()));
        self
    }
}

/// Shared configuration for Gmail API calls. Credentials are never formatted.
pub struct GmailCallContext {
    client: GmailHttpClient,
    api_base: Url,
    token: Zeroizing<String>,
    cancel: CancellationToken,
    max_retries: u32,
}

impl fmt::Debug for GmailCallContext {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("GmailCallContext")
            .field("api_base", &self.api_base)
            .field("token", &"[REDACTED]")
            .field("max_retries", &self.max_retries)
            .finish_non_exhaustive()
    }
}

impl GmailCallContext {
    /// Create a context for the pinned Gmail API origin.
    #[must_use]
    pub fn new(
        client: GmailHttpClient,
        token: String,
        cancel: CancellationToken,
        max_retries: u32,
    ) -> Self {
        Self {
            client,
            api_base: Url::parse(API_BASE).expect("static Gmail API URL"),
            token: Zeroizing::new(token),
            cancel,
            max_retries,
        }
    }

    #[cfg(test)]
    fn with_api_base(
        client: GmailHttpClient,
        token: String,
        cancel: CancellationToken,
        max_retries: u32,
        api_base: Url,
    ) -> Self {
        Self {
            client,
            api_base,
            token: Zeroizing::new(token),
            cancel,
            max_retries,
        }
    }

    /// Construct a context that directs requests to an HTTP loopback server for tests.
    #[cfg(feature = "test-support")]
    pub fn with_loopback(
        origin: &str,
        request_timeout: Duration,
        token: String,
        cancel: CancellationToken,
        max_retries: u32,
    ) -> Result<Self, GmailCallError> {
        let url = Url::parse(origin).map_err(|_| GmailCallError::InvalidArgument)?;
        if origin
            .strip_prefix("http://")
            .and_then(|s| s.split('/').next())
            .is_none_or(|authority| authority.contains('@') || authority.contains('\\'))
            || url.scheme() != "http"
            || url.host_str() != Some("127.0.0.1")
            || url.path() != "/"
            || url.query().is_some()
            || url.fragment().is_some()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return Err(GmailCallError::InvalidArgument);
        }
        Ok(Self::new(
            GmailHttpClient::with_loopback(request_timeout, origin),
            token,
            cancel,
            max_retries,
        ))
    }

    fn url(&self, path: &GmailPath, query: &[(&str, &str)]) -> Result<Url, GmailCallError> {
        let mut url = self.api_base.clone();
        if path.upload {
            url.set_path("/upload/gmail/v1/users/me/");
        }
        {
            let mut target = url
                .path_segments_mut()
                .map_err(|_| GmailCallError::InvalidArgument)?;
            target.pop_if_empty();
            for segment in &path.segments {
                target.push(segment);
            }
        }
        if !path.query.is_empty() || !query.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (key, value) in &path.query {
                pairs.append_pair(key, value);
            }
            pairs.extend_pairs(query.iter().copied());
        }
        Ok(url)
    }

    fn headers(&self, content_type: Option<&str>) -> Result<HeaderMap, GmailCallError> {
        let mut headers = HeaderMap::new();
        let mut authorization = HeaderValue::from_str(&format!("Bearer {}", self.token.as_str()))
            .map_err(|_| GmailCallError::InvalidArgument)?;
        authorization.set_sensitive(true);
        headers.insert(header::AUTHORIZATION, authorization);
        if let Some(value) = content_type {
            headers.insert(
                header::CONTENT_TYPE,
                HeaderValue::from_str(value).map_err(|_| GmailCallError::InvalidArgument)?,
            );
        }
        Ok(headers)
    }

    /// Fetch and decode a bounded JSON response.
    pub async fn get_json(
        &self,
        path: &GmailPath,
        query: &[(&str, &str)],
    ) -> Result<Value, GmailCallError> {
        let url = self.url(path, query)?;
        let headers = self.headers(None)?;
        for attempt in 0..=self.max_retries {
            let response = self
                .client
                .bounded_get(url.as_str(), headers.clone(), RESPONSE_LIMIT, &self.cancel)
                .await
                .map_err(|_| GmailCallError::RequestFailed)?;
            if response.status.as_u16() != 429 || attempt == self.max_retries {
                return decode(response);
            }
            let retry_after = response
                .headers
                .get(header::RETRY_AFTER)
                .and_then(|value| value.to_str().ok())
                .and_then(parse_retry_after);
            if retry_after.is_some_and(|seconds| seconds > 60) {
                return decode(response);
            }
            tokio::select! {
                _ = self.cancel.cancelled() => return Err(GmailCallError::RequestFailed),
                _ = tokio::time::sleep(retry_delay(attempt, retry_after)) => {}
            }
        }
        Err(GmailCallError::RequestFailed)
    }

    /// Submit a JSON mutation, respecting the safe retry policy.
    pub async fn mutate_json(
        &self,
        method: Method,
        path: &GmailPath,
        body: Option<Value>,
    ) -> Result<Value, GmailCallError> {
        let bytes = match body {
            Some(mut value) => {
                value.sort_all_objects();
                serde_json::to_vec(&value).map_err(|_| GmailCallError::InvalidArgument)?
            }
            None => Vec::new(),
        };
        self.mutate_raw(method, path, "application/json", bytes)
            .await
    }

    /// Submit a buffered media mutation.
    pub async fn mutate_raw(
        &self,
        method: Method,
        upload_path: &GmailPath,
        content_type: &str,
        bytes: impl Into<Bytes>,
    ) -> Result<Value, GmailCallError> {
        let url = self.url(upload_path, &[])?;
        let headers = self.headers(Some(content_type))?;
        let bytes = bytes.into();
        for attempt in 0..=self.max_retries {
            let mut request = Request::builder()
                .method(method.clone())
                .uri(url.as_str())
                .body(bytes.clone())
                .map_err(|_| GmailCallError::InvalidArgument)?;
            *request.headers_mut() = headers.clone();
            match self
                .client
                .mutation_once(
                    request,
                    RESPONSE_LIMIT,
                    &self.cancel,
                    attempt as usize,
                    self.max_retries as usize,
                )
                .await
            {
                Ok(response) if response.status.is_success() => return decode(response),
                Ok(response) => {
                    let retry_after = response
                        .headers
                        .get(header::RETRY_AFTER)
                        .and_then(|v| v.to_str().ok())
                        .and_then(parse_retry_after);
                    let rate_limit = serde_json::from_slice::<Value>(&response.body)
                        .ok()
                        .is_some_and(|body| {
                            body.pointer("/error/errors")
                                .and_then(Value::as_array)
                                .is_some_and(|errors| {
                                    !errors.is_empty()
                                        && errors.iter().all(|error| {
                                            matches!(
                                                error.get("reason").and_then(Value::as_str),
                                                Some("rateLimitExceeded" | "userRateLimitExceeded")
                                            )
                                        })
                                })
                        });
                    let failure = MutationFailure {
                        status: Some(response.status.as_u16()),
                        not_dispatched: false,
                        observed_stage: Stage::Response,
                        cause: TransportCause::Other,
                        rate_limit_403: rate_limit,
                        retry_after_seconds: retry_after,
                    };
                    let decision = mutation_retry_decision(
                        failure,
                        attempt as usize,
                        self.max_retries as usize,
                    );
                    match decision {
                        MutationDecision::OutcomeUnknown => {
                            return Err(GmailCallError::MutationOutcomeUnknown);
                        }
                        MutationDecision::Retry => {
                            let delay = retry_delay(attempt, retry_after);
                            tokio::select! { _ = self.cancel.cancelled() => return Err(GmailCallError::RequestFailed), _ = tokio::time::sleep(delay) => {} }
                        }
                        _ => return Err(GmailCallError::HttpStatus(response.status.as_u16())),
                    }
                }
                Err(GmailHttpError::Mutation(MutationTransportResult::Retry)) => continue,
                Err(GmailHttpError::Mutation(MutationTransportResult::OutcomeUnknown)) => {
                    return Err(GmailCallError::MutationOutcomeUnknown);
                }
                Err(GmailHttpError::InvalidRequest) => return Err(GmailCallError::InvalidArgument),
                Err(_) => return Err(GmailCallError::RequestFailed),
            }
        }
        Err(GmailCallError::RequestFailed)
    }
}

fn parse_retry_after(value: &str) -> Option<u64> {
    if !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit()) {
        Some(value.parse::<u64>().unwrap_or(u64::MAX))
    } else {
        None
    }
}

fn retry_delay(attempt: u32, retry_after: Option<u64>) -> Duration {
    use ring::rand::{SecureRandom, SystemRandom};
    let mut sample = [0_u8; 2];
    let _ = SystemRandom::new().fill(&mut sample);
    let base = 1_000_u64
        .saturating_mul(1_u64.checked_shl(attempt).unwrap_or(u64::MAX))
        .min(60_000);
    let jitter = u64::from(u16::from_ne_bytes(sample)) * base / (u64::from(u16::MAX) * 4);
    Duration::from_millis(
        base.saturating_add(jitter)
            .min(60_000)
            .max(retry_after.unwrap_or(0).saturating_mul(1_000)),
    )
}

fn decode(response: GmailResponse) -> Result<Value, GmailCallError> {
    if !response.status.is_success() {
        return Err(GmailCallError::HttpStatus(response.status.as_u16()));
    }
    if response.body.is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_slice(&response.body).map_err(|_| GmailCallError::InvalidJson)
}

#[cfg(test)]
#[path = "context_tests.rs"]
mod tests;

#[cfg(test)]
mod json_order_tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

    #[tokio::test]
    async fn gmail_mutation_sorts_nested_wire_bytes() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .mount(&server)
            .await;
        let context = GmailCallContext::with_api_base(
            GmailHttpClient::with_loopback(Duration::from_secs(5), &server.uri()),
            "synthetic-token".into(),
            CancellationToken::new(),
            0,
            Url::parse(API_BASE).unwrap(),
        );
        let body = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        context
            .mutate_json(Method::POST, &GmailPath::new("drafts").unwrap(), Some(body))
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].body, br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
