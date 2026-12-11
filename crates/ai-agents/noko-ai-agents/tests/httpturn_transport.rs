use bytes::Bytes;
use http::{HeaderMap, Method};
use noko_ai_agents::{core::RetryPolicy, driver::httpturn::*, executor::BoxFuture};
use noko_clock::{FakeClock, SystemClock};
use noko_redact::Redactor;
use proptest::prelude::*;
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn request() -> HttpRequest {
    HttpRequest {
        method: Method::GET,
        url: "http://localhost/".into(),
        headers: HeaderMap::new(),
        body: Bytes::new(),
        timeout: None,
    }
}
fn policy() -> RetryPolicy {
    RetryPolicy {
        max_attempts: 3,
        initial_delay_ms: 0,
        max_delay_ms: 0,
    }
}
proptest! {
    #[test] fn write_retry_laws(stage in 0u8..3, written in any::<bool>(), safe in any::<bool>()) {
        let stage = [DispatchStage::BeforeSend, DispatchStage::Sending, DispatchStage::Response][usize::from(stage)];
        let decision = decide(stage, written, safe);
        prop_assert_eq!(decision, if written { RetryDecision::Unknown } else if stage == DispatchStage::Response || !safe { RetryDecision::Stop } else { RetryDecision::Retry });
    }
}
struct MockTransport {
    calls: AtomicUsize,
    stage: DispatchStage,
    written: bool,
    status: Option<u16>,
    cancel: bool,
}
impl MockTransport {
    fn new(stage: DispatchStage, written: bool, status: Option<u16>, cancel: bool) -> Self {
        Self {
            calls: AtomicUsize::new(0),
            stage,
            written,
            status,
            cancel,
        }
    }
}
impl StreamingHttpTransport for MockTransport {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.cancel {
                cancel.cancel();
            }
            if let Some(status) = self.status {
                Ok(BufferedHttpResponse {
                    status,
                    headers: HeaderMap::new(),
                    body: Vec::new(),
                })
            } else {
                Err(TransportFailure::Transport {
                    stage: self.stage,
                    bytes_written: self.written,
                    message: "failure".into(),
                })
            }
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.cancel {
                cancel.cancel();
            }
            if let Some(status) = self.status {
                let (_, rx) = tokio::sync::mpsc::channel(1);
                Ok(StreamingHttpResponse {
                    status,
                    headers: HeaderMap::new(),
                    body: HttpBodyStream::Chunks(rx),
                })
            } else {
                Err(TransportFailure::Transport {
                    stage: self.stage,
                    bytes_written: self.written,
                    message: "failure".into(),
                })
            }
        })
    }
}
#[tokio::test]
async fn retries_only_safe_prewrite_failures() {
    for (stage, written, safe, expected) in [
        (DispatchStage::BeforeSend, false, true, 3),
        (DispatchStage::BeforeSend, false, false, 1),
        (DispatchStage::Sending, true, true, 1),
        (DispatchStage::BeforeSend, true, true, 1),
        (DispatchStage::Response, false, true, 1),
    ] {
        let transport = MockTransport::new(stage, written, None, false);
        let cancel = CancellationToken::new();
        assert!(
            execute_buffered_with_retry(
                &transport,
                request(),
                100,
                safe,
                policy(),
                &SystemClock,
                &cancel
            )
            .await
            .is_err()
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), expected);
        let transport = MockTransport::new(stage, written, None, false);
        assert!(
            execute_streaming_with_retry(
                &transport,
                request(),
                safe,
                policy(),
                &SystemClock,
                &cancel
            )
            .await
            .is_err()
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), expected);
    }
}
#[tokio::test]
async fn responses_and_cancellation_never_replay() {
    for status in [408, 409, 429, 500, 503] {
        let transport = MockTransport::new(DispatchStage::Response, false, Some(status), false);
        assert_eq!(
            execute_buffered_with_retry(
                &transport,
                request(),
                100,
                true,
                policy(),
                &SystemClock,
                &CancellationToken::new()
            )
            .await
            .unwrap()
            .status,
            status
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
        // Only the streaming turn path replays a refusal status.
        let streamed = if matches!(status, 429 | 503) { 3 } else { 1 };
        let transport = MockTransport::new(DispatchStage::Response, false, Some(status), false);
        assert_eq!(
            execute_streaming_with_retry(
                &transport,
                request(),
                true,
                policy(),
                &SystemClock,
                &CancellationToken::new()
            )
            .await
            .unwrap()
            .status,
            status
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), streamed);
    }
    for pre in [false, true] {
        let cancel = CancellationToken::new();
        if pre {
            cancel.cancel();
        }
        let transport = MockTransport::new(DispatchStage::BeforeSend, false, None, true);
        assert_eq!(
            execute_buffered_with_retry(
                &transport,
                request(),
                100,
                true,
                policy(),
                &SystemClock,
                &cancel
            )
            .await
            .unwrap_err(),
            TransportFailure::Cancelled
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), usize::from(!pre));
    }
}
#[tokio::test]
async fn refuses_all_redirects_before_reading() {
    let server = MockServer::start().await;
    for status in [300, 302, 304, 307, 308] {
        Mock::given(method("GET"))
            .and(path(format!("/{status}")))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/follow")
                    .set_body_string("body"),
            )
            .expect(1)
            .mount(&server)
            .await;
        let mut req = request();
        req.url = format!("{}/{status}", server.uri());
        let result = HttpxTransport::new()
            .send_buffered(req, 0, &CancellationToken::new())
            .await;
        assert_eq!(
            result.unwrap_err(),
            TransportFailure::RedirectRefused { status }
        );
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 5);
}
fn chunks(values: Vec<Bytes>) -> HttpBodyStream {
    let (tx, rx) = tokio::sync::mpsc::channel(values.len().max(1));
    for value in values {
        tx.try_send(Ok(value)).unwrap();
    }
    drop(tx);
    HttpBodyStream::Chunks(rx)
}
#[tokio::test]
async fn sse_chunked_utf8_and_limits() {
    let body = chunks(vec![
        Bytes::from_static(b":comment\r\nevent: x\r\ndata: \xe3"),
        Bytes::from_static(b"\x81\x82\r\ndata: second\r\n\r\n"),
    ]);
    let mut events = Vec::new();
    consume_sse(
        body,
        Duration::from_secs(60),
        MAX_SSE_LINE_BYTES,
        &SystemClock,
        &CancellationToken::new(),
        |event| events.push(event),
    )
    .await
    .unwrap();
    assert_eq!(
        events,
        vec![SseEvent {
            event: Some("x".into()),
            data: "あ\nsecond".into()
        }]
    );
    let result = consume_sse(
        chunks(vec![Bytes::from(vec![b'x'; MAX_SSE_LINE_BYTES + 1])]),
        Duration::from_secs(60),
        MAX_SSE_LINE_BYTES,
        &SystemClock,
        &CancellationToken::new(),
        |_| {},
    )
    .await;
    assert_eq!(
        result,
        Err(TransportFailure::BodyTooLarge {
            limit: MAX_SSE_LINE_BYTES as u64
        })
    );
}
#[tokio::test]
async fn sse_timeout_and_cancellation() {
    let clock = Arc::new(FakeClock::new(chrono::DateTime::UNIX_EPOCH));
    let (tx, rx) = tokio::sync::mpsc::channel(1);
    let c = clock.clone();
    let task = tokio::spawn(async move {
        consume_sse(
            HttpBodyStream::Chunks(rx),
            Duration::from_secs(60),
            100,
            c.as_ref(),
            &CancellationToken::new(),
            |_| {},
        )
        .await
    });
    while clock.pending_waiters() == 0 {
        tokio::task::yield_now().await;
    }
    clock.advance(Duration::from_secs(60));
    assert_eq!(task.await.unwrap(), Err(TransportFailure::IdleTimeout));
    drop(tx);
    let (_tx, rx) = tokio::sync::mpsc::channel(1);
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert_eq!(
        consume_sse(
            HttpBodyStream::Chunks(rx),
            Duration::from_secs(60),
            100,
            &SystemClock,
            &cancel,
            |_| {}
        )
        .await,
        Err(TransportFailure::Cancelled)
    );
}
#[tokio::test]
async fn excerpt_redacts_before_truncation() {
    let secret = "super-secret-token-crossing-boundary";
    let mut redactor = Redactor::new();
    redactor.register_secret(secret);
    let input = format!("{}{secret}end", "x".repeat(495));
    let excerpt = read_error_excerpt(
        chunks(vec![Bytes::from(input)]),
        &redactor,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(!excerpt.contains("super"));
    assert_eq!(excerpt.chars().count(), 500);
}

#[test]
fn backoff_is_clamped_and_stages_map() {
    let policy = RetryPolicy {
        max_attempts: 99,
        initial_delay_ms: 10_000,
        max_delay_ms: 90_000,
    };
    assert_eq!(backoff_delay_ms(&policy, 1), 10_000);
    assert_eq!(backoff_delay_ms(&policy, 2), 20_000);
    assert_eq!(backoff_delay_ms(&policy, 100), 60_000);
    use noko_httpx::Stage;
    for stage in [Stage::None, Stage::Dns, Stage::Connect, Stage::Tls] {
        assert_eq!(map_httpx_stage(stage), DispatchStage::BeforeSend);
    }
    for stage in [Stage::RequestWriting, Stage::RequestWritten] {
        assert_eq!(map_httpx_stage(stage), DispatchStage::Sending);
    }
    assert_eq!(map_httpx_stage(Stage::Response), DispatchStage::Response);
}

#[tokio::test]
async fn streaming_cancelled_before_and_during_dispatch() {
    for pre in [false, true] {
        let cancel = CancellationToken::new();
        if pre {
            cancel.cancel();
        }
        let transport = MockTransport::new(DispatchStage::BeforeSend, false, None, true);
        assert!(matches!(
            execute_streaming_with_retry(
                &transport,
                request(),
                true,
                policy(),
                &SystemClock,
                &cancel
            )
            .await,
            Err(TransportFailure::Cancelled)
        ));
        assert_eq!(transport.calls.load(Ordering::SeqCst), usize::from(!pre));
    }
}

#[tokio::test]
async fn retries_wait_for_fake_clock_backoff() {
    for streaming in [false, true] {
        let clock = Arc::new(FakeClock::new(chrono::DateTime::UNIX_EPOCH));
        let transport = Arc::new(MockTransport::new(
            DispatchStage::BeforeSend,
            false,
            None,
            false,
        ));
        let c = clock.clone();
        let t = transport.clone();
        let task = tokio::spawn(async move {
            let policy = RetryPolicy {
                max_attempts: 3,
                initial_delay_ms: 10,
                max_delay_ms: 15,
            };
            let cancel = CancellationToken::new();
            if streaming {
                assert!(
                    execute_streaming_with_retry(
                        t.as_ref(),
                        request(),
                        true,
                        policy,
                        c.as_ref(),
                        &cancel
                    )
                    .await
                    .is_err()
                );
            } else {
                assert!(
                    execute_buffered_with_retry(
                        t.as_ref(),
                        request(),
                        100,
                        true,
                        policy,
                        c.as_ref(),
                        &cancel
                    )
                    .await
                    .is_err()
                );
            }
        });
        while clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
        clock.advance(Duration::from_millis(9));
        tokio::task::yield_now().await;
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
        clock.advance(Duration::from_millis(1));
        while transport.calls.load(Ordering::SeqCst) < 2 || clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
        clock.advance(Duration::from_millis(14));
        tokio::task::yield_now().await;
        assert_eq!(transport.calls.load(Ordering::SeqCst), 2);
        clock.advance(Duration::from_millis(1));
        task.await.unwrap();
        assert_eq!(transport.calls.load(Ordering::SeqCst), 3);
    }
}

#[tokio::test]
async fn excerpt_redacts_secret_crossing_read_chunk_boundary() {
    let secret = format!("start{}end", "s".repeat(16_000));
    let mut redactor = Redactor::new();
    redactor.register_secret(secret.clone());
    let input = format!("{}{secret}", "x".repeat(495));
    let bytes = input.into_bytes();
    let body = chunks(vec![
        Bytes::copy_from_slice(&bytes[..16_384]),
        Bytes::copy_from_slice(&bytes[16_384..]),
    ]);
    let excerpt = read_error_excerpt(body, &redactor, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(excerpt, format!("{}[REDA", "x".repeat(495)));
}

#[tokio::test]
async fn excerpt_suppresses_colliding_secret() {
    let mut redactor = Redactor::with_min_secret_len(1);
    redactor.register_secret("REDACTED");
    let excerpt = read_error_excerpt(
        chunks(vec![Bytes::from_static(b"before REDACTED after")]),
        &redactor,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(excerpt.is_empty());
}
