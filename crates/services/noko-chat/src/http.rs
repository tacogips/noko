use std::time::Duration;

use bytes::Bytes;
use http::{Method, Request};
use noko_clock::{Clock, SystemClock};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, Outcome, RetryAfterAbove};
use noko_redact::Redactor;
use noko_retry::{Jitter, RetryError, RetryPolicy, Verdict};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::{ChatError, OutboundOutcome, RejectReason, SecretString};

pub(crate) struct Transport {
    base: Url,
    secret: SecretString,
    timeout: Duration,
    client: HttpxClient,
}

struct Failure {
    error: ChatError,
    retry_after: Option<Duration>,
    retryable: bool,
}

impl Transport {
    pub(crate) fn new(base: &str, secret: SecretString) -> Result<Self, ChatError> {
        let base = Url::parse(base).map_err(|_| ChatError::InvalidBaseUrl)?;
        if !matches!(base.scheme(), "http" | "https")
            || base.host_str().is_none()
            || !base.username().is_empty()
            || base.password().is_some()
        {
            return Err(ChatError::InvalidBaseUrl);
        }
        Ok(Self {
            base,
            secret,
            timeout: Duration::from_secs(35),
            client: Self::make_client(Duration::from_secs(35)),
        })
    }
    pub(crate) fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self.client = Self::make_client(timeout);
        self
    }
    pub(crate) fn timeout(&self) -> Duration {
        self.timeout
    }
    pub(crate) fn secret(&self) -> &str {
        self.secret.expose_secret()
    }
    pub(crate) fn url(&self, path: &str, params: &[(&str, String)]) -> Result<Url, ChatError> {
        let mut url = self.base.clone();
        let prefix = url.path().trim_end_matches('/');
        url.set_path(&format!("{prefix}/{path}"));
        if !params.is_empty() {
            url.query_pairs_mut()
                .extend_pairs(params.iter().map(|(k, v)| (*k, v.as_str())));
        }
        Ok(url)
    }
    fn make_client(timeout: Duration) -> HttpxClient {
        HttpxClient::new(ClientOptions {
            timeout: Some(timeout),
            ..Default::default()
        })
    }
    fn safe_error(&self, error: &impl std::fmt::Display) -> ChatError {
        let mut redact = Redactor::with_min_secret_len(1);
        redact.register_secret(self.secret());
        ChatError::Transport(redact.redact_str(&error.to_string()))
    }
    fn request(
        &self,
        method: Method,
        url: &Url,
        auth: Option<&str>,
        body: Option<&Value>,
    ) -> Result<Request<Bytes>, ChatError> {
        let mut builder = Request::builder().method(method).uri(url.as_str());
        if let Some(auth) = auth {
            builder = builder.header(http::header::AUTHORIZATION, auth);
        }
        let data = if let Some(body) = body {
            builder = builder.header(http::header::CONTENT_TYPE, "application/json");
            let mut body = body.clone();
            body.sort_all_objects();
            serde_json::to_vec(&body).map_err(|e| self.safe_error(&e))?
        } else {
            Vec::new()
        };
        builder
            .body(Bytes::from(data))
            .map_err(|e| self.safe_error(&e))
    }
    pub(crate) async fn poll(&self, url: Url, auth: Option<String>) -> Result<Value, ChatError> {
        let policy = RetryPolicy {
            max_attempts: 3,
            base_delay: Duration::from_millis(100),
            max_delay: Some(Duration::from_secs(60)),
            max_elapsed: None,
            max_exponent: 3,
            jitter: Jitter::None,
        };
        let cancel = CancellationToken::new();
        let (result, _) = noko_retry::execute(
            &SystemClock,
            cancel.clone(),
            &policy,
            true,
            |failure: &Failure| Verdict {
                retryable: failure.retryable,
                retry_after: failure.retry_after,
            },
            |_| async {
                let req = self
                    .request(Method::GET, &url, auth.as_deref(), None)
                    .map_err(|error| Failure {
                        error,
                        retryable: false,
                        retry_after: None,
                    })?;
                let response = self
                    .client
                    .execute(req, &cancel)
                    .await
                    .map_err(|e| Failure {
                        error: self.safe_error(&e),
                        retryable: false,
                        retry_after: None,
                    })?;
                let status = response.status();
                if !status.is_success() {
                    let retry_after = noko_httpx::parse_retry_after(
                        response.headers(),
                        SystemClock.now(),
                        Duration::from_secs(60),
                        RetryAfterAbove::ClampAbove,
                    );
                    let retryable = status.as_u16() == 429 || status.is_server_error();
                    let mut error = ChatError::HttpStatus(status.as_u16());
                    if !retryable
                        && let Ok(Ok(body)) = tokio::time::timeout(
                            self.timeout,
                            noko_httpx::read_body(response, 4 * 1024 * 1024),
                        )
                        .await
                        && let Some(code) = recognized_platform_error(&body)
                    {
                        error = ChatError::Platform(code);
                    }
                    return Err(Failure {
                        error,
                        retryable,
                        retry_after,
                    });
                }
                let body = tokio::time::timeout(
                    self.timeout,
                    noko_httpx::read_body(response, 4 * 1024 * 1024),
                )
                .await
                .map_err(|e| Failure {
                    error: self.safe_error(&e),
                    retryable: false,
                    retry_after: None,
                })?
                .map_err(|e| Failure {
                    error: self.safe_error(&e),
                    retryable: false,
                    retry_after: None,
                })?;
                serde_json::from_slice(&body).map_err(|_| Failure {
                    error: ChatError::InvalidResponse,
                    retryable: false,
                    retry_after: None,
                })
            },
        )
        .await;
        result.map_err(|e| match e {
            RetryError::Operation(failure) => failure.error,
            RetryError::NotStarted => ChatError::Transport("request cancelled".into()),
        })
    }
    pub(crate) async fn send(
        &self,
        url: Url,
        auth: Option<String>,
        payload: Result<Value, RejectReason>,
        body_has_ok: bool,
    ) -> OutboundOutcome {
        let payload = match payload {
            Ok(value) => value,
            Err(reason) => return OutboundOutcome::Rejected(reason),
        };
        let Ok(req) = self.request(Method::POST, &url, auth.as_deref(), Some(&payload)) else {
            return OutboundOutcome::Rejected(RejectReason::Transport);
        };
        match self.client.execute(req, &CancellationToken::new()).await {
            Ok(response) if response.status().is_success() && body_has_ok => {
                match tokio::time::timeout(
                    self.timeout,
                    noko_httpx::read_body(response, 4 * 1024 * 1024),
                )
                .await
                {
                    Ok(Ok(body)) => match serde_json::from_slice::<Value>(&body) {
                        Ok(value) => match value.get("ok").and_then(Value::as_bool) {
                            Some(true) => OutboundOutcome::Delivered,
                            Some(false) => OutboundOutcome::Rejected(RejectReason::Platform(
                                crate::PlatformError::from_body(&value),
                            )),
                            None => OutboundOutcome::Uncertain,
                        },
                        Err(_) => OutboundOutcome::Uncertain,
                    },
                    _ => OutboundOutcome::Uncertain,
                }
            }
            Ok(response) if response.status().is_success() => OutboundOutcome::Delivered,
            Ok(response) => {
                let status = response.status().as_u16();
                if body_has_ok
                    && let Ok(Ok(body)) = tokio::time::timeout(
                        self.timeout,
                        noko_httpx::read_body(response, 4 * 1024 * 1024),
                    )
                    .await
                    && let Some(code) = recognized_platform_error(&body)
                {
                    return OutboundOutcome::Rejected(RejectReason::Platform(code));
                }
                OutboundOutcome::Rejected(RejectReason::HttpStatus(status))
            }
            Err(HttpxError::Transport { failure, .. }) if failure.outcome() == Outcome::Unknown => {
                OutboundOutcome::Uncertain
            }
            Err(_) => OutboundOutcome::Rejected(RejectReason::Transport),
        }
    }
}

fn recognized_platform_error(body: &[u8]) -> Option<crate::PlatformError> {
    let value: Value = serde_json::from_slice(body).ok()?;
    if value.get("ok").and_then(Value::as_bool) != Some(false) {
        return None;
    }
    let code = crate::PlatformError::from_body(&value);
    (code != crate::PlatformError::Other).then_some(code)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn request_body_uses_feature_off_json_bytes() {
        let transport = Transport::new(
            "https://example.test",
            SecretString::new("synthetic-token".into()),
        )
        .unwrap();
        let body: Value = serde_json::from_str(r#"{"z":{"y":1,"a":2},"a":0}"#).unwrap();
        let request = transport
            .request(Method::POST, &transport.base, None, Some(&body))
            .unwrap();
        assert_eq!(request.body().as_ref(), br#"{"a":0,"z":{"a":2,"y":1}}"#);
    }

    #[test]
    fn safe_error_redacts_token_in_url() {
        let transport = Transport::new(
            "https://example.test",
            SecretString::new("synthetic-token".into()),
        )
        .unwrap();
        let error = transport
            .safe_error(&"request https://example.test/botsynthetic-token/getUpdates failed");
        assert!(!error.to_string().contains("synthetic-token"));
    }
}
