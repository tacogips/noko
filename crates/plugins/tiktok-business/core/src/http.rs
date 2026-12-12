//! Pinned provider transport and response decoding.
use crate::{
    error::TikTokError,
    json::verify_no_duplicate_keys,
    redact::Redactor,
    retry::{self, Cause, Mode, Stage},
};
use bytes::Bytes;
use http::{Method, Request};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy};
use serde_json::Value;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

pub const BASE_URL: &str = "https://business-api.tiktok.com/open_api/v1.3/";
pub const MAX_BODY: u64 = 8 * 1024 * 1024;
pub type TikTokData = Value;
pub type RequestId = String;

pub struct TikTokRequest<'a> {
    pub method: Method,
    pub path: &'a str,
    pub body: Option<Value>,
    pub credential: &'a str,
    pub additional_secrets: &'a [&'a str],
    pub mode: Mode,
}

#[derive(Default)]
pub struct TikTokExecutor {
    origin: Option<String>,
    #[cfg(test)]
    failure: Option<std::sync::Arc<TestFailure>>,
}
#[cfg(test)]
struct TestFailure {
    stage: noko_httpx::Stage,
    kind: std::io::ErrorKind,
    body: bool,
    attempts: std::sync::atomic::AtomicUsize,
}
impl TikTokExecutor {
    /// Explicitly enable the pinned production transport.
    #[must_use]
    pub fn live() -> Self {
        Self {
            origin: Some(BASE_URL.to_owned()),
            #[cfg(test)]
            failure: None,
        }
    }

    /// Construct an isolated loopback transport for offline integration tests.
    pub fn loopback_for_testing(origin: &str) -> Result<Self, TikTokError> {
        let url = noko_httpx::validate_endpoint(origin)
            .map_err(|_| TikTokError::InvalidArgument("invalid loopback origin".into()))?;
        let valid_ip = url
            .host_str()
            .and_then(|s| s.trim_matches(['[', ']']).parse::<std::net::IpAddr>().ok())
            .is_some_and(|ip| ip.is_loopback());
        if url.scheme() != "http"
            || !valid_ip
            || url.port().is_none()
            || url.path() != "/"
            || url.query().is_some()
            || url.fragment().is_some()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return Err(TikTokError::InvalidArgument(
                "invalid loopback origin".into(),
            ));
        }
        Ok(Self {
            origin: Some(url.to_string()),
            #[cfg(test)]
            failure: None,
        })
    }
    /// Execute a pinned request with a 45 second total deadline.
    pub async fn execute(
        &self,
        request: &TikTokRequest<'_>,
    ) -> Result<(TikTokData, RequestId), TikTokError> {
        self.execute_with_attempt_limit(request, retry::MAX_ATTEMPTS)
            .await
    }

    /// Execute a pinned request once, with the same deadline and response validation.
    pub async fn execute_once(
        &self,
        request: &TikTokRequest<'_>,
    ) -> Result<(TikTokData, RequestId), TikTokError> {
        self.execute_with_attempt_limit(request, 1).await
    }

    async fn execute_with_attempt_limit(
        &self,
        request: &TikTokRequest<'_>,
        attempt_limit: u32,
    ) -> Result<(TikTokData, RequestId), TikTokError> {
        tokio::time::timeout(
            Duration::from_secs(45),
            self.execute_inner(request, attempt_limit),
        )
        .await
        .map_err(|_| TikTokError::TransportFailure("request deadline exceeded".into()))?
    }

    async fn execute_inner(
        &self,
        request: &TikTokRequest<'_>,
        attempt_limit: u32,
    ) -> Result<(TikTokData, RequestId), TikTokError> {
        if (request.mode == Mode::SafeRead && request.method != Method::GET)
            || (request.mode == Mode::Write && request.method != Method::POST)
        {
            return Err(TikTokError::InvalidArgument(
                "method does not match operation tier".into(),
            ));
        }
        if request.credential.is_empty() {
            return Err(TikTokError::MissingCredential);
        }
        if request.path.is_empty()
            || request.path.starts_with('/')
            || request.path.contains('\\')
            || request.path.contains('#')
            || request.path.split('/').any(|p| p == "." || p == "..")
        {
            return Err(TikTokError::InvalidArgument("invalid API path".into()));
        }
        let origin = self.origin.as_deref().ok_or_else(|| {
            TikTokError::InvalidConfiguration("transport is not configured".into())
        })?;
        let base = url::Url::parse(origin)
            .map_err(|_| TikTokError::InvalidConfiguration("invalid origin".into()))?;
        let url = base
            .join(request.path)
            .map_err(|_| TikTokError::InvalidArgument("invalid API path".into()))?;
        let same_origin = url.scheme() == base.scheme()
            && url.host() == base.host()
            && url.port_or_known_default() == base.port_or_known_default();
        let valid_path = if origin == BASE_URL {
            url.path().starts_with("/open_api/v1.3/")
        } else {
            true
        };
        if !same_origin || !valid_path || !url.username().is_empty() || url.password().is_some() {
            return Err(TikTokError::InvalidArgument("invalid API origin".into()));
        }
        let body = request
            .body
            .as_ref()
            .map(|value| {
                let mut value = value.clone();
                value.sort_all_objects();
                serde_json::to_vec(&value)
            })
            .transpose()
            .map_err(|_| TikTokError::InvalidArgument("invalid request body".into()))?
            .unwrap_or_default();
        let mut redact = Redactor::default();
        redact.add(request.credential.to_owned());
        for secret in request.additional_secrets {
            redact.add((*secret).to_owned());
        }
        let client = HttpxClient::new(ClientOptions {
            timeout: Some(Duration::from_secs(30)),
            redirect: RedirectPolicy::RefuseRedirects,
            ..Default::default()
        });
        for attempt in 1..=attempt_limit {
            let retry_delay = (attempt < attempt_limit)
                .then_some(attempt)
                .and_then(retry::backoff);
            let http_request = Request::builder()
                .method(request.method.clone())
                .uri(url.as_str())
                .header("Access-Token", request.credential)
                .header(http::header::CONTENT_TYPE, "application/json")
                .body(Bytes::from(body.clone()))
                .map_err(|_| TikTokError::InvalidArgument("invalid request".into()))?;
            let cancel = CancellationToken::new();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
            #[cfg(test)]
            let injected = self.failure.as_ref().filter(|f| !f.body).map(|f| {
                f.attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let mut tracker = noko_httpx::DispatchTracker {
                    https: true,
                    observer_attached: true,
                    ..Default::default()
                };
                tracker.step(noko_httpx::Event::AttemptStart);
                match f.stage {
                    noko_httpx::Stage::Dns => {
                        tracker.step(noko_httpx::Event::DnsStart);
                        tracker.step(noko_httpx::Event::DnsDone(false));
                    }
                    noko_httpx::Stage::Connect => {
                        tracker.step(noko_httpx::Event::DnsDone(true));
                        tracker.step(noko_httpx::Event::ConnectStart);
                        tracker.step(noko_httpx::Event::ConnectDone(false));
                    }
                    noko_httpx::Stage::Tls => {
                        tracker.step(noko_httpx::Event::DnsDone(true));
                        tracker.step(noko_httpx::Event::ConnectDone(true));
                        tracker.step(noko_httpx::Event::TlsStart);
                        tracker.step(noko_httpx::Event::TlsFailed);
                    }
                    _ => unreachable!(),
                }
                HttpxError::Transport {
                    failure: tracker.classify(
                        None,
                        Some(noko_httpx::ErrInfo {
                            is_context: f.kind == std::io::ErrorKind::TimedOut,
                            is_dns: f.stage == noko_httpx::Stage::Dns,
                        }),
                    ),
                    source: Box::new(if f.kind == std::io::ErrorKind::TimedOut {
                        std::io::Error::new(
                            f.kind,
                            std::io::Error::new(
                                std::io::ErrorKind::ConnectionRefused,
                                "token+raw token%2Braw secret+raw secret%2Braw",
                            ),
                        )
                    } else {
                        std::io::Error::new(f.kind, "token+raw token%2Braw secret+raw secret%2Braw")
                    }),
                }
            });
            #[cfg(test)]
            let dispatch = if let Some(error) = injected {
                Ok(Err(error))
            } else {
                tokio::time::timeout_at(deadline, client.execute(http_request, &cancel)).await
            };
            #[cfg(not(test))]
            let dispatch =
                tokio::time::timeout_at(deadline, client.execute(http_request, &cancel)).await;
            let response = match dispatch {
                Err(_) => {
                    if retry::allows_retry(request.mode, retry::Class::UnknownTransient, attempt)
                        && let Some(delay) = retry_delay
                    {
                        tokio::time::sleep(delay).await;
                        continue;
                    }
                    return Err(TikTokError::TransportFailure(
                        "request deadline exceeded".into(),
                    ));
                }
                Ok(Ok(response)) => response,
                Ok(Err(error)) => {
                    let (class, proven) = classify_transport(&error);
                    if (request.mode == Mode::SafeRead || proven)
                        && retry::allows_retry(request.mode, class, attempt)
                        && let Some(delay) = retry_delay
                    {
                        tokio::time::sleep(delay).await;
                        continue;
                    }
                    return Err(TikTokError::TransportFailure(
                        redact.scrub(&error.to_string())?,
                    ));
                }
            };
            let status = response.status().as_u16();
            #[cfg(test)]
            let injected_body = self.failure.as_ref().filter(|f| f.body).map(|f| {
                f.attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                HttpxError::Body(Box::new(std::io::Error::new(
                    f.kind,
                    "injected body failure",
                )))
            });
            #[cfg(test)]
            let result = if let Some(error) = injected_body {
                Ok(Err(error))
            } else {
                tokio::time::timeout_at(deadline, noko_httpx::read_body(response, MAX_BODY)).await
            };
            #[cfg(not(test))]
            let result =
                tokio::time::timeout_at(deadline, noko_httpx::read_body(response, MAX_BODY)).await;
            let data = match result {
                Ok(Ok(data)) => data,
                Ok(Err(HttpxError::BodyTooLarge { .. })) => {
                    return Err(TikTokError::ResponseTooLarge);
                }
                other => {
                    let (cause, message) = match other {
                        Err(_) => (Cause::Timeout, "request deadline exceeded".to_owned()),
                        Ok(Err(error)) => (error_cause(&error), redact.scrub(&error.to_string())?),
                        Ok(Ok(_)) => unreachable!(),
                    };
                    let class = retry::classify(Stage::ResponseReading, cause);
                    if request.mode == Mode::SafeRead
                        && retry::allows_retry(request.mode, class, attempt)
                        && let Some(delay) = retry_delay
                    {
                        tokio::time::sleep(delay).await;
                        continue;
                    }
                    return Err(TikTokError::TransportFailure(message));
                }
            };
            let parsed = std::str::from_utf8(&data).ok().and_then(|raw| {
                verify_no_duplicate_keys(raw).ok()?;
                serde_json::from_str::<Value>(raw).ok()
            });
            let throttled = parsed
                .as_ref()
                .and_then(|value| value.get("code"))
                .and_then(Value::as_i64)
                == Some(40100);
            if !throttled
                && retry::allows_http_retry(request.mode, status, attempt)
                && let Some(delay) = retry_delay
            {
                tokio::time::sleep(delay).await;
                continue;
            }
            let value =
                parsed.ok_or_else(|| TikTokError::InvalidResponse("invalid JSON".into()))?;
            return decode_envelope(status, value, &redact);
        }
        Err(TikTokError::TransportFailure("retry limit reached".into()))
    }
}

fn scrub_value(mut value: Value, redact: &Redactor) -> Result<Value, TikTokError> {
    value.sort_all_objects();
    let serialized = serde_json::to_string(&value)
        .map_err(|_| TikTokError::InvalidResponse("invalid JSON".into()))?;
    let output = redact.scrub_json(&serialized)?;
    serde_json::from_str(&output).map_err(|_| TikTokError::InvalidResponse("invalid JSON".into()))
}

pub(crate) fn classify_transport(error: &HttpxError) -> (retry::Class, bool) {
    let HttpxError::Transport { failure, source } = error else {
        return (retry::Class::UnknownPermanent, false);
    };
    let stage = if failure.not_dispatched() {
        failure.last_stage
    } else {
        failure.stage
    };
    let stage = match stage {
        noko_httpx::Stage::None => Stage::None,
        noko_httpx::Stage::Dns => Stage::Dns,
        noko_httpx::Stage::Connect => Stage::Connect,
        noko_httpx::Stage::Tls => Stage::Tls,
        noko_httpx::Stage::RequestWriting | noko_httpx::Stage::RequestWritten => {
            Stage::RequestWriting
        }
        noko_httpx::Stage::Response => Stage::ResponseReading,
    };
    (
        retry::classify(stage, error_cause(source.as_ref())),
        failure.not_dispatched(),
    )
}

fn error_cause(source: &(dyn std::error::Error + 'static)) -> Cause {
    let mut current: Option<&(dyn std::error::Error + 'static)> = Some(source);
    let mut cause = Cause::Other;
    while let Some(error) = current {
        if error.is::<tokio::time::error::Elapsed>() {
            cause = Cause::Timeout;
            break;
        }
        if let Some(io) = error.downcast_ref::<std::io::Error>() {
            cause = match io.kind() {
                std::io::ErrorKind::TimedOut => return Cause::Timeout,
                std::io::ErrorKind::ConnectionRefused => Cause::ConnectionRefused,
                std::io::ErrorKind::ConnectionReset => Cause::Reset,
                std::io::ErrorKind::NetworkUnreachable | std::io::ErrorKind::HostUnreachable => {
                    Cause::Offline
                }
                _ => cause,
            };
        }
        current = error.source();
    }
    cause
}

pub(crate) fn decode_envelope(
    status: u16,
    value: Value,
    redact: &Redactor,
) -> Result<(TikTokData, RequestId), TikTokError> {
    let id = redact.scrub(
        value
            .get("request_id")
            .and_then(Value::as_str)
            .unwrap_or(""),
    )?;
    let code = value
        .get("code")
        .and_then(Value::as_i64)
        .ok_or_else(|| TikTokError::InvalidResponse("missing provider code".into()))?;
    if !(200..300).contains(&status) || code != 0 {
        let message = redact.scrub(
            value
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("provider rejected request"),
        )?;
        return Err(TikTokError::ProviderFailure {
            message,
            request_id: id,
        });
    }
    let data = value
        .get("data")
        .cloned()
        .ok_or_else(|| TikTokError::InvalidResponse("missing data".into()))?;
    Ok((scrub_value(data, redact)?, id))
}
#[cfg(test)]
mod tests {
    #[test]
    fn scrub_value_encoded_and_marker_fails_closed() {
        let mut redactor = super::Redactor::default();
        redactor.add("a/b".into());
        let input = serde_json::json!({"values": ["before a/b after", "a%2Fb"]});
        let once = super::scrub_value(input, &redactor).expect("safe JSON");
        assert!(!once.to_string().contains("a%2Fb"));
        let mut unsafe_redactor = super::Redactor::default();
        unsafe_redactor.add("REDACTED".into());
        assert!(
            super::scrub_value(serde_json::json!({"value":"REDACTED"}), &unsafe_redactor).is_err()
        );
    }

    use super::*;
    use serde_json::json;
    #[tokio::test]
    async fn response_retry_counts_differ_by_tier() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/read"))
            .respond_with(
                ResponseTemplate::new(503)
                    .set_body_json(json!({"code":0,"data":{},"request_id":"x"})),
            )
            .expect(3)
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/write"))
            .respond_with(
                ResponseTemplate::new(503)
                    .set_body_json(json!({"code":0,"data":{},"request_id":"x"})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let executor = TikTokExecutor {
            origin: Some(format!("{}/", server.uri())),
            failure: None,
        };
        let read = TikTokRequest {
            method: Method::GET,
            path: "read",
            body: None,
            credential: "token",
            additional_secrets: &[],
            mode: Mode::SafeRead,
        };
        let write = TikTokRequest {
            method: Method::POST,
            path: "write",
            body: Some(json!({})),
            credential: "token",
            additional_secrets: &[],
            mode: Mode::Write,
        };
        assert!(executor.execute(&read).await.is_err());
        assert!(executor.execute(&write).await.is_err());
    }
    #[tokio::test]
    async fn throttle_redirect_and_large_response_fail_closed() {
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};
        let server = MockServer::start().await;
        Mock::given(path("/throttle"))
            .respond_with(
                ResponseTemplate::new(429)
                    .set_body_json(json!({"code":40100,"message":"throttled"})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/redirect"))
            .respond_with(ResponseTemplate::new(302).insert_header("Location", "/target"))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/target"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        Mock::given(path("/large"))
            .respond_with(
                ResponseTemplate::new(200).set_body_bytes(vec![b'x'; MAX_BODY as usize + 1]),
            )
            .expect(1)
            .mount(&server)
            .await;
        let executor = TikTokExecutor {
            origin: Some(format!("{}/", server.uri())),
            failure: None,
        };
        for path in ["throttle", "redirect", "large"] {
            let request = TikTokRequest {
                method: Method::GET,
                path,
                body: None,
                credential: "token",
                additional_secrets: &[],
                mode: Mode::SafeRead,
            };
            let result = executor.execute(&request).await;
            if path == "large" {
                assert!(matches!(result, Err(TikTokError::ResponseTooLarge)));
            } else {
                assert!(result.is_err());
            }
        }
    }
    #[tokio::test]
    async fn injected_dispatch_timeout_and_predispatch_attempts() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        for (stage, kind, expected) in [
            (noko_httpx::Stage::Dns, std::io::ErrorKind::TimedOut, 1),
            (noko_httpx::Stage::Connect, std::io::ErrorKind::TimedOut, 1),
            (noko_httpx::Stage::Dns, std::io::ErrorKind::Other, 3),
            (noko_httpx::Stage::Tls, std::io::ErrorKind::Other, 1),
            (
                noko_httpx::Stage::Connect,
                std::io::ErrorKind::ConnectionRefused,
                3,
            ),
        ] {
            let failure = Arc::new(TestFailure {
                stage,
                kind,
                body: false,
                attempts: AtomicUsize::new(0),
            });
            let executor = TikTokExecutor {
                origin: Some(BASE_URL.to_owned()),
                failure: Some(failure.clone()),
            };
            let request = TikTokRequest {
                method: Method::POST,
                path: "ad/status/update/",
                body: None,
                credential: "token",
                additional_secrets: &[],
                mode: Mode::Write,
            };
            assert!(executor.execute(&request).await.is_err());
            assert_eq!(failure.attempts.load(Ordering::SeqCst), expected);
        }
    }
    #[tokio::test]
    async fn tls_failure_is_permanent_for_reads_and_writes() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        for (mode, method) in [(Mode::SafeRead, Method::GET), (Mode::Write, Method::POST)] {
            let failure = Arc::new(TestFailure {
                stage: noko_httpx::Stage::Tls,
                kind: std::io::ErrorKind::Other,
                body: false,
                attempts: AtomicUsize::new(0),
            });
            let executor = TikTokExecutor {
                origin: Some(BASE_URL.to_owned()),
                failure: Some(failure.clone()),
            };
            let request = TikTokRequest {
                method,
                path: "ad/get/",
                body: None,
                credential: "token",
                additional_secrets: &[],
                mode,
            };
            assert!(executor.execute(&request).await.is_err());
            assert_eq!(failure.attempts.load(Ordering::SeqCst), 1);
        }
    }
    #[test]
    fn nested_timeout_wins_over_connection_refused() {
        let error = std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "inner"),
        );
        assert_eq!(error_cause(&error), Cause::Timeout);
    }
    #[tokio::test]
    async fn default_transport_fails_closed_and_loopback_is_bounded() {
        let request = TikTokRequest {
            method: Method::GET,
            path: "ad/get/",
            body: None,
            credential: "token",
            additional_secrets: &[],
            mode: Mode::SafeRead,
        };
        assert!(matches!(
            TikTokExecutor::default().execute(&request).await,
            Err(TikTokError::InvalidConfiguration(_))
        ));
        for invalid in [
            "http://example.com:1234/",
            "http://@127.0.0.1:1234/",
            "http://127.0.0.1:1234/#fragment",
            "https://127.0.0.1:1234/",
            "http://127.0.0.1:1234/other/",
            "http://127.0.0.1:1234/?x=1",
            "http://127.0.0.1/",
        ] {
            assert!(
                TikTokExecutor::loopback_for_testing(invalid).is_err(),
                "{invalid}"
            );
        }
        assert!(TikTokExecutor::loopback_for_testing("http://127.0.0.1:1234/").is_ok());
    }
    #[tokio::test]
    async fn transport_error_never_exposes_invocation_secrets() {
        use std::sync::{Arc, atomic::AtomicUsize};
        let failure = Arc::new(TestFailure {
            stage: noko_httpx::Stage::Tls,
            kind: std::io::ErrorKind::Other,
            body: false,
            attempts: AtomicUsize::new(0),
        });
        let executor = TikTokExecutor {
            origin: Some(BASE_URL.to_owned()),
            failure: Some(failure),
        };
        let secrets = ["secret+raw"];
        let request = TikTokRequest {
            method: Method::POST,
            path: "ad/status/update/",
            body: None,
            credential: "token+raw",
            additional_secrets: &secrets,
            mode: Mode::Write,
        };
        let result = executor.execute(&request).await.unwrap_err().to_string();
        for secret in ["token+raw", "token%2Braw", "secret+raw", "secret%2Braw"] {
            assert!(!result.contains(secret));
        }
    }
    #[tokio::test]
    async fn body_failures_retry_only_reads() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        for (index, kind) in [
            std::io::ErrorKind::TimedOut,
            std::io::ErrorKind::ConnectionReset,
            std::io::ErrorKind::NetworkUnreachable,
            std::io::ErrorKind::HostUnreachable,
        ]
        .into_iter()
        .enumerate()
        {
            let endpoint = format!("/body/{index}");
            for (mode, method_name, expected) in
                [(Mode::SafeRead, "GET", 3), (Mode::Write, "POST", 1)]
            {
                Mock::given(path(endpoint.as_str()))
                    .and(method(method_name))
                    .respond_with(ResponseTemplate::new(200).set_body_string("{}"))
                    .expect(expected)
                    .mount(&server)
                    .await;
                let failure = Arc::new(TestFailure {
                    stage: noko_httpx::Stage::Response,
                    kind,
                    body: true,
                    attempts: AtomicUsize::new(0),
                });
                let executor = TikTokExecutor {
                    origin: Some(format!("{}/", server.uri())),
                    failure: Some(failure.clone()),
                };
                let request = TikTokRequest {
                    method: if mode == Mode::SafeRead {
                        Method::GET
                    } else {
                        Method::POST
                    },
                    path: endpoint.trim_start_matches('/'),
                    body: None,
                    credential: "token",
                    additional_secrets: &[],
                    mode,
                };
                assert!(executor.execute(&request).await.is_err());
                assert_eq!(failure.attempts.load(Ordering::SeqCst), expected as usize);
            }
        }
    }
    #[tokio::test]
    async fn loopback_executor_redacts_all_secrets_in_success_and_error() {
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};
        let server = MockServer::start().await;
        Mock::given(path("/ok")).respond_with(ResponseTemplate::new(200).set_body_json(json!({"code":0,"data":{"value":"token+raw token%2Braw secret+raw secret%2Braw"},"request_id":"token%2Braw secret+raw"}))).expect(1).mount(&server).await;
        Mock::given(path("/error")).respond_with(ResponseTemplate::new(400).set_body_json(json!({"code":1,"message":"token+raw secret%2Braw","request_id":"token%2Braw secret+raw"}))).expect(1).mount(&server).await;
        let executor = TikTokExecutor::loopback_for_testing(&format!("{}/", server.uri())).unwrap();
        let secrets = ["secret+raw"];
        let request = |path| TikTokRequest {
            method: Method::GET,
            path,
            body: None,
            credential: "token+raw",
            additional_secrets: &secrets,
            mode: Mode::SafeRead,
        };
        let (data, id) = executor.execute(&request("ok")).await.unwrap();
        let success = format!("{data} {id}");
        for secret in ["token+raw", "token%2Braw", "secret+raw", "secret%2Braw"] {
            assert!(!success.contains(secret));
        }
        let error = executor
            .execute(&request("error"))
            .await
            .unwrap_err()
            .to_string();
        for secret in ["token+raw", "token%2Braw", "secret+raw", "secret%2Braw"] {
            assert!(!error.contains(secret));
        }
        assert!(success.contains("[REDACTED]"));
        assert!(error.contains("[REDACTED]"));
    }
    #[test]
    fn success_and_failure_redact_credentials_and_request_ids() {
        let mut redact = Redactor::default();
        redact.add("a+b c".into());
        let result = decode_envelope(
            200,
            json!({"code":0,"data":{"value":"a+b c"},"request_id":"a%2Bb%20c"}),
            &redact,
        );
        assert!(matches!(result, Err(TikTokError::Redaction(_))));
        let result = decode_envelope(
            400,
            json!({"code":1,"message":"a+b c","request_id":"a%2Bb+c"}),
            &redact,
        );
        assert!(matches!(result, Err(TikTokError::Redaction(_))));
    }
}
