//! Multi-turn history and refused-request replay for the HTTP vendor drivers.
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, header::RETRY_AFTER};
use noko_ai_agents::{
    core::*,
    driver::{
        anthropic::AnthropicDriver, gemini::GeminiDriver, httpturn::*, openrouter::OpenRouterDriver,
    },
    executor::*,
};
use noko_clock::{FakeClock, SystemClock};
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Script {
    responses: Mutex<VecDeque<(u16, Option<&'static str>, String)>>,
    requests: Mutex<Vec<HttpRequest>>,
}
impl Script {
    fn new(responses: Vec<(u16, Option<&'static str>, String)>) -> Arc<Self> {
        Arc::new(Self {
            responses: Mutex::new(responses.into()),
            requests: Mutex::default(),
        })
    }
    fn calls(&self) -> usize {
        self.requests.lock().unwrap().len()
    }
    fn body(&self, index: usize) -> Value {
        serde_json::from_slice(&self.requests.lock().unwrap()[index].body).unwrap()
    }
    fn next(&self, req: HttpRequest) -> (u16, HeaderMap, String) {
        self.requests.lock().unwrap().push(req);
        let (status, retry_after, body) = self.responses.lock().unwrap().pop_front().unwrap();
        let mut headers = HeaderMap::new();
        if let Some(value) = retry_after {
            headers.insert(RETRY_AFTER, HeaderValue::from_static(value));
        }
        (status, headers, body)
    }
}
impl StreamingHttpTransport for Script {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let (status, headers, body) = self.next(req);
            Ok(BufferedHttpResponse {
                status,
                headers,
                body: body.into_bytes(),
            })
        })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let (status, headers, body) = self.next(req);
            let (tx, rx) = tokio::sync::mpsc::channel(1);
            tx.send(Ok(Bytes::from(body))).await.unwrap();
            Ok(StreamingHttpResponse {
                status,
                headers,
                body: HttpBodyStream::Chunks(rx),
            })
        })
    }
}
struct Client;
impl ClientHandle for Client {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
}
struct Sink;
impl EventSink for Sink {
    fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}
fn config(vendor: Vendor) -> SessionConfig {
    let mut env = EnvMap::new();
    env.insert(
        vendor.default_api_key_env().unwrap().into(),
        "secret-token".into(),
    );
    SessionConfig {
        vendor,
        protocol_version: "1.0".into(),
        model: Some("model".into()),
        system_prompt: Some("system".into()),
        working_dir: None,
        executable: None,
        arguments: vec![],
        env,
        extra_env: Default::default(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::None,
        mcp_servers: vec![],
        vendor_session_id: None,
        session_reuse: false,
        retry: RetryPolicy {
            max_attempts: 3,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: Default::default(),
    }
}
async fn session(vendor: Vendor, transport: Arc<Script>) -> Box<dyn Session> {
    let clock = Arc::new(SystemClock);
    let driver: Box<dyn Executor> = match vendor {
        Vendor::Anthropic => Box::new(AnthropicDriver::new(transport, clock)),
        Vendor::Gemini => Box::new(GeminiDriver::new(transport, clock)),
        Vendor::OpenRouter => Box::new(OpenRouterDriver::new(transport, clock)),
        _ => panic!("unsupported fixture vendor"),
    };
    driver
        .open_session(config(vendor), Arc::new(Client))
        .await
        .unwrap()
}
async fn prompt(session: &mut Box<dyn Session>, text: &str) -> Result<TurnResult, AgentError> {
    session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: text.into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink,
        )
        .await
}
fn reply(vendor: Vendor, text: &str) -> (u16, Option<&'static str>, String) {
    let event = match vendor {
        Vendor::Anthropic => json!({"delta":{"type":"text_delta","text":text}}),
        Vendor::Gemini => json!({"candidates":[{"content":{"parts":[{"text":text}]}}]}),
        _ => json!({"choices":[{"delta":{"content":text}}]}),
    };
    (200, None, format!("data: {event}\n\n"))
}

#[tokio::test]
async fn later_turns_replay_completed_turns_and_skip_failed_ones() {
    for vendor in [Vendor::Anthropic, Vendor::Gemini, Vendor::OpenRouter] {
        let transport = Script::new(vec![
            reply(vendor, "one"),
            (500, None, String::new()),
            reply(vendor, "two"),
        ]);
        let mut session = session(vendor, transport.clone()).await;
        prompt(&mut session, "first").await.unwrap();
        prompt(&mut session, "lost").await.unwrap_err();
        prompt(&mut session, "second").await.unwrap();
        let body = transport.body(2);
        match vendor {
            Vendor::Anthropic => {
                assert_eq!(
                    body["messages"],
                    json!([
                        {"role":"user","content":[{"type":"text","text":"first"}]},
                        {"role":"assistant","content":[{"type":"text","text":"one"}]},
                        {"role":"user","content":[{"type":"text","text":"second"}]}
                    ])
                );
                assert_eq!(body["system"], "system");
            }
            Vendor::Gemini => {
                assert_eq!(
                    body["contents"],
                    json!([
                        {"role":"user","parts":[{"text":"first"}]},
                        {"role":"model","parts":[{"text":"one"}]},
                        {"role":"user","parts":[{"text":"second"}]}
                    ])
                );
                assert_eq!(body["systemInstruction"]["parts"][0]["text"], "system");
            }
            _ => assert_eq!(
                body["messages"],
                json!([
                    {"role":"system","content":"system"},
                    {"role":"user","content":[{"type":"text","text":"first"}]},
                    {"role":"assistant","content":"one"},
                    {"role":"user","content":[{"type":"text","text":"second"}]}
                ])
            ),
        }
    }
}

#[tokio::test]
async fn refused_requests_are_replayed_within_the_attempt_budget() {
    for status in [429, 503, 529] {
        let transport = Script::new(vec![
            (status, Some("0"), String::new()),
            (status, None, String::new()),
            reply(Vendor::Anthropic, "done"),
        ]);
        let mut session = session(Vendor::Anthropic, transport.clone()).await;
        assert_eq!(
            prompt(&mut session, "go").await.unwrap().result_text,
            "done"
        );
        assert_eq!(transport.calls(), 3, "{status}");
    }
    let transport = Script::new(vec![(429, None, String::new()); 3]);
    let mut session = session(Vendor::Anthropic, transport.clone()).await;
    let error = prompt(&mut session, "go").await.unwrap_err().to_string();
    assert!(error.contains("429"), "{error}");
    assert_eq!(transport.calls(), 3);
}

#[tokio::test]
async fn excessive_retry_after_and_unsafe_methods_are_not_replayed() {
    let transport = Script::new(vec![(429, Some("3600"), String::new())]);
    let mut session = session(Vendor::Anthropic, transport.clone()).await;
    prompt(&mut session, "go").await.unwrap_err();
    assert_eq!(transport.calls(), 1);

    let transport = Script::new(vec![(503, Some("0"), String::new())]);
    let request = HttpRequest {
        method: Method::POST,
        url: "https://example.com/".into(),
        headers: HeaderMap::new(),
        body: Bytes::new(),
        timeout: None,
    };
    let response = execute_streaming_with_retry(
        transport.as_ref(),
        request,
        false,
        config(Vendor::Anthropic).retry,
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 503);
    assert_eq!(transport.calls(), 1);
}

#[tokio::test]
async fn retry_after_is_waited_out_and_cancellable() {
    for cancelled in [false, true] {
        let clock = Arc::new(FakeClock::new(chrono::DateTime::UNIX_EPOCH));
        let transport = Script::new(vec![
            (429, Some("5"), String::new()),
            (200, None, String::new()),
        ]);
        let cancel = CancellationToken::new();
        let (c, t, token) = (clock.clone(), transport.clone(), cancel.clone());
        let task = tokio::spawn(async move {
            let request = HttpRequest {
                method: Method::POST,
                url: "https://example.com/".into(),
                headers: HeaderMap::new(),
                body: Bytes::new(),
                timeout: None,
            };
            let policy = RetryPolicy {
                max_attempts: 2,
                initial_delay_ms: 10,
                max_delay_ms: 10,
            };
            execute_streaming_with_retry(t.as_ref(), request, true, policy, c.as_ref(), &token)
                .await
                .map(|response| response.status)
        });
        while clock.pending_waiters() == 0 {
            assert!(!task.is_finished(), "request ended without waiting");
            tokio::task::yield_now().await;
        }
        clock.advance(Duration::from_millis(4_999));
        tokio::task::yield_now().await;
        assert_eq!(transport.calls(), 1);
        if cancelled {
            cancel.cancel();
            assert_eq!(task.await.unwrap(), Err(TransportFailure::Cancelled));
            assert_eq!(transport.calls(), 1);
        } else {
            clock.advance(Duration::from_millis(1));
            assert_eq!(task.await.unwrap(), Ok(200));
            assert_eq!(transport.calls(), 2);
        }
    }
}

#[test]
fn status_delay_is_jittered_and_honors_retry_after() {
    let policy = RetryPolicy {
        max_attempts: 5,
        initial_delay_ms: 1_000,
        max_delay_ms: 8_000,
    };
    let now = chrono::DateTime::UNIX_EPOCH;
    let none = HeaderMap::new();
    let delay = |headers: &HeaderMap, attempt, sample| {
        status_retry_delay(&policy, attempt, headers, now, sample)
    };
    assert_eq!(delay(&none, 1, 0.0), Some(Duration::from_millis(500)));
    assert_eq!(delay(&none, 1, 1.0), Some(Duration::from_millis(1_000)));
    assert_eq!(delay(&none, 3, 0.5), Some(Duration::from_millis(3_000)));
    let mut headers = HeaderMap::new();
    for (value, expected) in [
        ("30", Some(Duration::from_secs(30))),
        ("0", Some(Duration::from_millis(500))),
        ("garbage", Some(Duration::from_millis(500))),
        ("61", None),
        ("99999999999999999999999", None),
    ] {
        headers.insert(RETRY_AFTER, HeaderValue::from_static(value));
        assert_eq!(delay(&headers, 1, 0.0), expected, "{value}");
    }
    assert_eq!(RetryableStatus::from_status(500), None);
    assert_eq!(
        RetryableStatus::from_status(529),
        Some(RetryableStatus::Overloaded)
    );
}
