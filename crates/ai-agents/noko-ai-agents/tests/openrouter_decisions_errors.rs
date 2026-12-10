//! Status, retry and sanitization behavior over a local mock server.
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::HttpxTransport,
    utilities::openrouter_decisions::{
        self, ClientConfig, DecisionsError, DecisionsRequest, RetryClass,
    },
};
use noko_clock::{Clock, InstantUtc, SystemClock};
use serde_json::json;
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

#[derive(Default)]
struct ManualClock {
    sleeps: AtomicUsize,
}
impl Clock for ManualClock {
    fn now(&self) -> InstantUtc {
        SystemClock.now()
    }
    fn sleep(&self, _: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        self.sleeps.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {})
    }
    fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        self.sleeps.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {})
    }
}
fn request() -> DecisionsRequest {
    serde_json::from_value(json!({"model":"perplexity/pplx-decider-v1.3","state":"context","questions":{"answer":{"type":"noul","instructions":"classify"}}})).unwrap()
}
#[tokio::test]
async fn statuses_map_and_retry_only_when_permitted() {
    for status in [
        400, 401, 402, 403, 404, 413, 429, 500, 502, 503, 524, 529, 418,
    ] {
        let retryable = [429, 500, 502, 503, 524, 529].contains(&status);
        let attempts = if retryable { 3 } else { 1 };
        assert!(matches!(
            (openrouter_decisions::retry_class(status), retryable),
            (RetryClass::Retryable, true) | (RetryClass::Terminal, false)
        ));
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(
                ResponseTemplate::new(status)
                    .set_body_json(json!({"error":{"code":status,"message":"synthetic failure"}})),
            )
            .expect(attempts)
            .mount(&server)
            .await;
        let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
        config.base_url = format!("{}/api", server.uri());
        config.allow_loopback_http = true;
        let clock = ManualClock::default();
        let result = openrouter_decisions::evaluate(
            request(),
            &config,
            &HttpxTransport::new(),
            &clock,
            &CancellationToken::new(),
        )
        .await;
        let error = result.unwrap_err();
        assert!(
            match status {
                400 => matches!(error, DecisionsError::BadRequest),
                401 => matches!(error, DecisionsError::Unauthorized),
                402 => matches!(error, DecisionsError::InsufficientCredits),
                403 => matches!(error, DecisionsError::Forbidden),
                404 => matches!(error, DecisionsError::NotFound),
                413 => matches!(error, DecisionsError::PayloadTooLarge),
                429 => matches!(error, DecisionsError::RateLimited),
                500 => matches!(error, DecisionsError::ServerError),
                502 => matches!(error, DecisionsError::BadGateway),
                503 => matches!(error, DecisionsError::Unavailable),
                524 => matches!(error, DecisionsError::Timeout),
                529 => matches!(error, DecisionsError::Overloaded),
                _ => matches!(error, DecisionsError::UnexpectedStatus(418)),
            },
            "status {status}: {error:?}"
        );
        assert_eq!(clock.sleeps.load(Ordering::SeqCst) as u64, attempts - 1);
    }
}

#[tokio::test]
async fn live_noul_error_is_bad_request_without_retry() {
    let body = std::fs::read(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../testdata/openrouter-decisions/seed/error_noul_missing_guidance.json"
    ))
    .unwrap();
    let envelope = openrouter_decisions::parse_error_envelope(&body, "synthetic-credential")
        .expect("valid error envelope");
    assert_eq!(envelope.code, 400);
    assert!(matches!(
        openrouter_decisions::retry_class(400),
        RetryClass::Terminal
    ));
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(400).set_body_bytes(body))
        .expect(1)
        .mount(&server)
        .await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    let clock = ManualClock::default();
    let result = openrouter_decisions::evaluate(
        request(),
        &config,
        &HttpxTransport::new(),
        &clock,
        &CancellationToken::new(),
    )
    .await;
    assert!(matches!(result, Err(DecisionsError::BadRequest)));
    assert_eq!(clock.sleeps.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn provider_error_does_not_expose_key_like_message() {
    let server = MockServer::start().await;
    let secret = "sk-or-v1-synthetic-test-value-0123456789abcdef";
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({"error":{"code":400,"message":format!("credential {secret}")},"user_id":"synthetic-user"})))
        .expect(1).mount(&server).await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    let error = openrouter_decisions::evaluate(
        request(),
        &config,
        &HttpxTransport::new(),
        &ManualClock::default(),
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(!format!("{error:?} {error}").contains(secret));
}

#[test]
fn parsed_envelope_drops_metadata_and_redacts_key() {
    let secret = "sk-or-v1-synthetic-test-value-0123456789abcdef";
    let bearer = "synthetic-bearer-token";
    let credential = "configured-credential";
    let body = serde_json::to_vec(&json!({"error":{"code":400,"message":format!("credential {secret}; Bearer {bearer}; configured {credential}"),"metadata":{"secret":secret}},"user_id":"synthetic-user"})).unwrap();
    let envelope = openrouter_decisions::parse_error_envelope(&body, credential).unwrap();
    assert_eq!(envelope.code, 400);
    assert!(!envelope.message.contains(secret));
    assert!(!envelope.message.contains(bearer));
    assert!(!envelope.message.contains(credential));
    assert!(envelope.message.chars().count() <= 256);
}

#[derive(Default)]
struct RecordingClock(std::sync::Mutex<Vec<Duration>>);
impl Clock for RecordingClock {
    fn now(&self) -> InstantUtc {
        SystemClock.now()
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        self.0.lock().unwrap().push(duration);
        Box::pin(async {})
    }
    fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
}

#[tokio::test]
async fn retry_after_is_obeyed_and_clamped() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(429).insert_header("Retry-After", "20"))
        .expect(3)
        .mount(&server)
        .await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    let clock = RecordingClock::default();
    let result = openrouter_decisions::evaluate(
        request(),
        &config,
        &HttpxTransport::new(),
        &clock,
        &CancellationToken::new(),
    )
    .await;
    assert!(matches!(result, Err(DecisionsError::RateLimited)));
    assert_eq!(*clock.0.lock().unwrap(), vec![Duration::from_secs(8); 2]);
}

struct FailingTransport {
    calls: AtomicUsize,
    stage: noko_ai_agents::driver::httpturn::DispatchStage,
    written: bool,
    pending: bool,
    entered: tokio::sync::Notify,
}
impl noko_ai_agents::driver::httpturn::StreamingHttpTransport for FailingTransport {
    fn send_buffered<'a>(
        &'a self,
        _: noko_ai_agents::driver::httpturn::HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> noko_ai_agents::executor::BoxFuture<
        'a,
        Result<
            noko_ai_agents::driver::httpturn::BufferedHttpResponse,
            noko_ai_agents::driver::httpturn::TransportFailure,
        >,
    > {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.entered.notify_one();
            if self.pending {
                std::future::pending::<()>().await;
            }
            Err(
                noko_ai_agents::driver::httpturn::TransportFailure::Transport {
                    stage: self.stage,
                    bytes_written: self.written,
                    message: "synthetic".into(),
                },
            )
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: noko_ai_agents::driver::httpturn::HttpRequest,
        _: &'a CancellationToken,
    ) -> noko_ai_agents::executor::BoxFuture<
        'a,
        Result<
            noko_ai_agents::driver::httpturn::StreamingHttpResponse,
            noko_ai_agents::driver::httpturn::TransportFailure,
        >,
    > {
        Box::pin(async { unreachable!("only buffered requests are used") })
    }
}
fn failing(
    stage: noko_ai_agents::driver::httpturn::DispatchStage,
    written: bool,
    pending: bool,
) -> FailingTransport {
    FailingTransport {
        calls: AtomicUsize::new(0),
        stage,
        written,
        pending,
        entered: tokio::sync::Notify::new(),
    }
}

#[tokio::test]
async fn retries_only_unwritten_before_send_failures() {
    use noko_ai_agents::driver::httpturn::DispatchStage;
    let config = ClientConfig::new(SecretString::new("synthetic-credential"));
    for (stage, written, expected) in [
        (DispatchStage::BeforeSend, false, 3),
        (DispatchStage::Sending, true, 1),
    ] {
        let transport = failing(stage, written, false);
        let result = openrouter_decisions::evaluate(
            request(),
            &config,
            &transport,
            &ManualClock::default(),
            &CancellationToken::new(),
        )
        .await;
        assert!(
            matches!(result, Err(DecisionsError::Transport { unknown_outcome }) if unknown_outcome == written)
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), expected);
    }
}

#[tokio::test]
async fn cancellation_before_and_during_send() {
    use noko_ai_agents::driver::httpturn::DispatchStage;
    let config = ClientConfig::new(SecretString::new("synthetic-credential"));
    let transport = failing(DispatchStage::Sending, true, true);
    let cancel = CancellationToken::new();
    cancel.cancel();
    let result = openrouter_decisions::evaluate(
        request(),
        &config,
        &transport,
        &ManualClock::default(),
        &cancel,
    )
    .await;
    assert!(matches!(result, Err(DecisionsError::Cancelled)));
    assert_eq!(transport.calls.load(Ordering::SeqCst), 0);
    let cancel = CancellationToken::new();
    let clock = ManualClock::default();
    let work = openrouter_decisions::evaluate(request(), &config, &transport, &clock, &cancel);
    let trigger = async {
        transport.entered.notified().await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(work, trigger);
    assert!(matches!(result, Err(DecisionsError::Cancelled)));
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn cancellation_while_reading_response_body() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let (finish_tx, finish_rx) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut bytes = [0; 4096];
        assert!(socket.read(&mut bytes).await.unwrap() > 0);
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\n{")
            .await
            .unwrap();
        ready_tx.send(()).unwrap();
        let _ = finish_rx.await;
    });
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("http://{address}/api");
    config.allow_loopback_http = true;
    let cancel = CancellationToken::new();
    let clock = ManualClock::default();
    let transport = HttpxTransport::new();
    let work = openrouter_decisions::evaluate(request(), &config, &transport, &clock, &cancel);
    let trigger = async {
        ready_rx.await.unwrap();
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(work, trigger);
    assert!(matches!(result, Err(DecisionsError::Cancelled)));
    finish_tx.send(()).unwrap();
    server.await.unwrap();
}

#[test]
fn parsed_envelope_suppresses_colliding_secret() {
    let body = serde_json::to_vec(&json!({"error":{"code":400,"message":"before REDACTED after"}}))
        .unwrap();
    let envelope = openrouter_decisions::parse_error_envelope(&body, "REDACTED").unwrap();
    assert!(envelope.message.is_empty());
}
