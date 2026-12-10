use bytes::Bytes;
use noko_ai_agents::{
    core::*,
    driver::{
        anthropic::AnthropicDriver, cursorapi::CursorApiDriver, gemini::GeminiDriver, httpturn::*,
        openai::OpenAiDriver, openrouter::OpenRouterDriver,
    },
    executor::*,
};
use noko_clock::SystemClock;
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

struct Mock {
    requests: Mutex<Vec<HttpRequest>>,
    body: &'static str,
    status: u16,
    fail: bool,
}
impl StreamingHttpTransport for Mock {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.requests.lock().unwrap().push(req);
            if self.fail {
                return Err(TransportFailure::Transport {
                    stage: DispatchStage::BeforeSend,
                    bytes_written: false,
                    message: "secret-token REDACTED".into(),
                });
            }
            Ok(BufferedHttpResponse {
                status: self.status,
                headers: Default::default(),
                body: self.body.as_bytes().to_vec(),
            })
        })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.requests.lock().unwrap().push(req);
            if self.fail {
                return Err(TransportFailure::Transport {
                    stage: DispatchStage::BeforeSend,
                    bytes_written: false,
                    message: "secret-token REDACTED".into(),
                });
            }
            let (tx, rx) = tokio::sync::mpsc::channel(1);
            tx.send(Ok(Bytes::from_static(self.body.as_bytes())))
                .await
                .unwrap();
            drop(tx);
            Ok(StreamingHttpResponse {
                status: self.status,
                headers: Default::default(),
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
#[derive(Default)]
struct Sink(Mutex<Vec<AgentEvent>>);
impl EventSink for Sink {
    fn emit(&self, e: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(e);
            Ok(())
        })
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
        system_prompt: None,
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
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: Default::default(),
    }
}
fn input() -> TurnInput {
    TurnInput {
        prompt: "hello".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    }
}
fn mock(body: &'static str, status: u16, fail: bool) -> Arc<Mock> {
    Arc::new(Mock {
        requests: Mutex::new(vec![]),
        body,
        status,
        fail,
    })
}
fn driver(v: Vendor, m: Arc<Mock>) -> Box<dyn Executor> {
    let c = Arc::new(SystemClock);
    match v {
        Vendor::OpenAi => Box::new(OpenAiDriver::new(m, c)),
        Vendor::Anthropic => Box::new(AnthropicDriver::new(m, c)),
        Vendor::Gemini => Box::new(GeminiDriver::new(m, c)),
        Vendor::OpenRouter => Box::new(OpenRouterDriver::new(m, c)),
        Vendor::CursorApi => Box::new(CursorApiDriver::new(m, c)),
        _ => panic!(),
    }
}
async fn session(v: Vendor, m: Arc<Mock>, cfg: SessionConfig) -> Box<dyn Session> {
    driver(v, m)
        .open_session(cfg, Arc::new(Client))
        .await
        .unwrap()
}
#[tokio::test]
async fn vendor_stream_protocols() {
    for (v, stream, path, field) in [
        (
            Vendor::OpenAi,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"usage\":{\"input_tokens\":3}}}\n\n",
            "/responses",
            "web_search",
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\ndata: {\"usage\":{\"output_tokens\":2}}\n\n",
            "/messages",
            "web_search_20250305",
        ),
        (
            Vendor::Gemini,
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":2}}\n\n",
            ":streamGenerateContent",
            "google_search",
        ),
        (
            Vendor::OpenRouter,
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: {\"usage\":{\"prompt_tokens\":2}}\n\ndata: [DONE]\n\n",
            "/chat/completions",
            "include_usage",
        ),
    ] {
        let m = mock(stream, 200, false);
        let mut cfg = config(v);
        cfg.web_search = true;
        let mut s = session(v, m.clone(), cfg).await;
        let sink = Sink::default();
        let result = s
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        assert_eq!(result.result_text, "hi");
        assert!(result.usage.is_some());
        assert!(
            sink.0
                .lock()
                .unwrap()
                .iter()
                .any(|e| matches!(e,AgentEvent::TextDelta(t) if t=="hi"))
        );
        let reqs = m.requests.lock().unwrap();
        assert!(reqs[0].url.contains(path));
        assert!(String::from_utf8_lossy(&reqs[0].body).contains(field));
    }
}
#[tokio::test]
async fn cursor_options_and_single_attempt() {
    let m = mock("{\"id\":\"a1\",\"status\":\"RUNNING\"}", 200, false);
    let mut cfg = config(Vendor::CursorApi);
    cfg.vendor_session_id = Some("old".into());
    cfg.cursor_api = Some(CursorApiOptions {
        repository_url: Some("https://example.com/repo".into()),
        starting_ref: Some("main".into()),
        work_on_current_branch: Some(false),
        auto_create_pr: Some(false),
    });
    let mut s = session(Vendor::CursorApi, m.clone(), cfg).await;
    let sink = Sink::default();
    let result = s
        .prompt(CancellationToken::new(), input(), &sink)
        .await
        .unwrap();
    assert_eq!(result.vendor_session_id.as_deref(), Some("a1"));
    {
        let reqs = m.requests.lock().unwrap();
        let body: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
        assert_eq!(body["workOnCurrentBranch"], false);
        assert_eq!(body["autoCreatePr"], false);
        assert_eq!(body["repos"][0]["startingRef"], "main");
        assert!(body.get("previous_response_id").is_none());
    }
    let failed = mock("", 200, true);
    let mut cfg = config(Vendor::CursorApi);
    cfg.retry.max_attempts = 5;
    let mut s = session(Vendor::CursorApi, failed.clone(), cfg).await;
    assert!(
        s.prompt(CancellationToken::new(), input(), &sink)
            .await
            .is_err()
    );
    assert_eq!(failed.requests.lock().unwrap().len(), 1);
}
#[tokio::test]
async fn validation_and_redaction() {
    let m = mock("", 200, false);
    let mut cfg = config(Vendor::CursorApi);
    cfg.web_search = true;
    let mut s = session(Vendor::CursorApi, m.clone(), cfg).await;
    assert!(matches!(
        s.prompt(CancellationToken::new(), input(), &Sink::default())
            .await,
        Err(AgentError::InvalidParams(_))
    ));
    assert!(m.requests.lock().unwrap().is_empty());
    let m = mock("secret-token", 500, false);
    let mut s = session(Vendor::Gemini, m.clone(), config(Vendor::Gemini)).await;
    let err = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err();
    assert!(!err.to_string().contains("secret-token"));
    assert_eq!(m.requests.lock().unwrap().len(), 1);
    let m = mock("", 200, true);
    let mut s = session(Vendor::Gemini, m.clone(), config(Vendor::Gemini)).await;
    let err = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err();
    assert!(!err.to_string().contains("secret-token"));
}

#[tokio::test]
async fn openai_resume_headers_and_oversized_image_preflight() {
    let m = mock(
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"new-id\"}}\n\n",
        200,
        false,
    );
    let mut cfg = config(Vendor::OpenAi);
    cfg.vendor_session_id = Some("old-id".into());
    let mut s = session(Vendor::OpenAi, m.clone(), cfg).await;
    let mut large = input();
    large.images.push(ImageInput {
        mime_type: "image/png".into(),
        data_base64: Some("x".repeat(20 * 1024 * 1024 + 1)),
        local_path: None,
    });
    assert!(matches!(
        s.prompt(CancellationToken::new(), large, &Sink::default())
            .await,
        Err(AgentError::InvalidParams(_))
    ));
    assert!(m.requests.lock().unwrap().is_empty());
    let result = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    assert_eq!(result.vendor_session_id.as_deref(), Some("new-id"));
    let reqs = m.requests.lock().unwrap();
    let b: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
    assert_eq!(b["previous_response_id"], "old-id");
    assert_eq!(
        reqs[0].headers[http::header::AUTHORIZATION],
        "Bearer secret-token"
    );
}
#[tokio::test]
async fn cursor_image_and_option_omission() {
    let m = mock("{\"id\":\"a\"}", 200, false);
    let mut s = session(Vendor::CursorApi, m.clone(), config(Vendor::CursorApi)).await;
    let mut i = input();
    i.images.push(ImageInput {
        mime_type: "image/png".into(),
        data_base64: Some("YQ==".into()),
        local_path: None,
    });
    assert!(matches!(
        s.prompt(CancellationToken::new(), i, &Sink::default())
            .await,
        Err(AgentError::InvalidParams(_))
    ));
    assert!(m.requests.lock().unwrap().is_empty());
    s.prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    let reqs = m.requests.lock().unwrap();
    let body: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
    assert!(body.get("repos").is_none());
    assert!(body.get("autoCreatePr").is_none());
    assert!(body.get("workOnCurrentBranch").is_none());
    assert_eq!(
        reqs[0].headers[http::header::AUTHORIZATION],
        "Basic c2VjcmV0LXRva2VuOg=="
    );
}
#[tokio::test]
async fn response_errors_are_redacted_and_never_retried() {
    for vendor in [
        Vendor::OpenAi,
        Vendor::Anthropic,
        Vendor::Gemini,
        Vendor::OpenRouter,
        Vendor::CursorApi,
    ] {
        let m = mock("secret-token", 500, false);
        let mut cfg = config(vendor);
        cfg.retry.max_attempts = 4;
        let mut s = session(vendor, m.clone(), cfg).await;
        let err = s
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap_err();
        assert!(!err.to_string().contains("secret-token"));
        assert!(matches!(err, AgentError::Transport { code: -32010, .. }));
        assert_eq!(m.requests.lock().unwrap().len(), 1);
    }
}

struct LiveStream(Mutex<Option<tokio::sync::mpsc::Receiver<Result<Bytes, String>>>>);
impl StreamingHttpTransport for LiveStream {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async {
            Err(TransportFailure::BodyIo(
                "unexpected buffered request".into(),
            ))
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            Ok(StreamingHttpResponse {
                status: 200,
                headers: Default::default(),
                body: HttpBodyStream::Chunks(self.0.lock().unwrap().take().unwrap()),
            })
        })
    }
}
#[tokio::test]
async fn deltas_arrive_before_stream_ends() {
    let (tx, rx) = tokio::sync::mpsc::channel(1);
    let transport = Arc::new(LiveStream(Mutex::new(Some(rx))));
    let driver = OpenAiDriver::new(transport, Arc::new(SystemClock));
    let mut s = driver
        .open_session(config(Vendor::OpenAi), Arc::new(Client))
        .await
        .unwrap();
    let sink = Arc::new(Sink::default());
    let sink2 = sink.clone();
    let task = tokio::spawn(async move {
        s.prompt(CancellationToken::new(), input(), sink2.as_ref())
            .await
    });
    tx.send(Ok(Bytes::from_static(
        b"data: {\"type\":\"response.output_text.delta\",\"delta\":\"early\"}\n\n",
    )))
    .await
    .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(1), async {
        loop {
            if !sink.0.lock().unwrap().is_empty() {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    drop(tx);
    assert_eq!(task.await.unwrap().unwrap().result_text, "early");
}

#[tokio::test]
async fn anthropic_headers_and_thinking_are_forwarded() {
    let m = mock(
        "data: {\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"reason\"}}\n\ndata: {\"delta\":{\"type\":\"text_delta\",\"text\":\"answer\"}}\n\n",
        200,
        false,
    );
    let mut cfg = config(Vendor::Anthropic);
    cfg.web_search = true;
    let mut s = session(Vendor::Anthropic, m.clone(), cfg).await;
    let sink = Sink::default();
    assert_eq!(
        s.prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap()
            .result_text,
        "answer"
    );
    assert!(
        sink.0
            .lock()
            .unwrap()
            .iter()
            .any(|event| matches!(event,AgentEvent::ThinkingDelta(t) if t=="reason"))
    );
    let reqs = m.requests.lock().unwrap();
    assert_eq!(reqs[0].headers["x-api-key"], "secret-token");
    assert_eq!(reqs[0].headers["anthropic-version"], "2023-06-01");
    let value: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
    assert_eq!(value["max_tokens"], 4096);
    assert_eq!(value["tools"][0]["type"], "web_search_20250305");
}
struct UrlFailure {
    calls: std::sync::atomic::AtomicUsize,
    written: bool,
}
impl StreamingHttpTransport for UrlFailure {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async { unreachable!() })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Err(TransportFailure::Transport {
                stage: DispatchStage::Sending,
                bytes_written: self.written,
                message: req.url,
            })
        })
    }
}
#[tokio::test]
async fn gemini_url_error_and_postwrite_are_safe() {
    let transport = Arc::new(UrlFailure {
        calls: std::sync::atomic::AtomicUsize::new(0),
        written: true,
    });
    let mut cfg = config(Vendor::Gemini);
    cfg.retry.max_attempts = 4;
    let driver = GeminiDriver::new(transport.clone(), Arc::new(SystemClock));
    let mut s = driver.open_session(cfg, Arc::new(Client)).await.unwrap();
    let err = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err();
    assert!(!err.to_string().contains("secret-token"));
    assert!(matches!(
        err,
        AgentError::Transport {
            code: -32010,
            unknown_outcome: true,
            ..
        }
    ));
    assert_eq!(transport.calls.load(std::sync::atomic::Ordering::SeqCst), 1);
    let m = mock(
        "URL https://generativelanguage.googleapis.com/v1beta/models/model:streamGenerateContent?alt=sse&key=secret-token",
        500,
        false,
    );
    let mut s = session(Vendor::Gemini, m, config(Vendor::Gemini)).await;
    let err = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err();
    assert!(!err.to_string().contains("secret-token"));
}
#[tokio::test]
async fn gemini_redacts_form_encoded_credentials_in_transport_errors() {
    let transport = Arc::new(UrlFailure {
        calls: std::sync::atomic::AtomicUsize::new(0),
        written: true,
    });
    let mut cfg = config(Vendor::Gemini);
    cfg.env
        .insert("GEMINI_API_KEY".into(), "space secret+token".into());
    let driver = GeminiDriver::new(transport, Arc::new(SystemClock));
    let mut session = driver.open_session(cfg, Arc::new(Client)).await.unwrap();
    let err = session
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err()
        .to_string();
    assert!(!err.contains("space secret+token"));
    assert!(!err.contains("space+secret%2Btoken"));
    assert!(err.contains("key=[REDACTED]"));
}
#[tokio::test]
async fn cursor_env_fallback_snapshot_and_no_reuse() {
    let m = mock(
        "{\"id\":\"agent-id\",\"status\":\"RUNNING\",\"latestRunId\":\"run\",\"url\":\"https://example.test\"}",
        200,
        false,
    );
    let mut cfg = config(Vendor::CursorApi);
    cfg.env.insert(
        "CURSOR_REPOSITORY_URL".into(),
        "https://example.test/repo".into(),
    );
    cfg.env.insert("CURSOR_STARTING_REF".into(), "main".into());
    cfg.env
        .insert("CURSOR_WORK_ON_CURRENT_BRANCH".into(), "false".into());
    cfg.env
        .insert("CURSOR_AUTO_CREATE_PR".into(), "false".into());
    cfg.vendor_session_id = Some("old".into());
    let mut s = session(Vendor::CursorApi, m.clone(), cfg).await;
    let sink = Sink::default();
    s.prompt(CancellationToken::new(), input(), &sink)
        .await
        .unwrap();
    s.prompt(CancellationToken::new(), input(), &sink)
        .await
        .unwrap();
    let events = sink.0.lock().unwrap();
    assert!(
        matches!(&events[0],AgentEvent::ResponseSnapshot(t) if t.contains("agent-id") && t.contains("RUNNING") && t.contains("run"))
    );
    drop(events);
    let reqs = m.requests.lock().unwrap();
    assert_eq!(reqs.len(), 2);
    for req in reqs.iter() {
        let body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
        assert_eq!(body["repos"][0]["url"], "https://example.test/repo");
        assert_eq!(body["repos"][0]["startingRef"], "main");
        assert_eq!(body["workOnCurrentBranch"], false);
        assert_eq!(body["autoCreatePr"], false);
        assert!(!String::from_utf8_lossy(&req.body).contains("agent-id"));
    }
}
#[tokio::test]
async fn redaction_precedes_excerpt_truncation() {
    let body: &'static str =
        Box::leak(format!("{}secret-token{}", "x".repeat(495), "x".repeat(100)).into_boxed_str());
    let m = mock(body, 500, false);
    let mut s = session(Vendor::OpenAi, m, config(Vendor::OpenAi)).await;
    let err = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap_err();
    let AgentError::Transport { message, .. } = err else {
        panic!("wrong error")
    };
    assert!(!message.contains("secret-token"));
    assert!(!message.contains("secret"));
    assert!(message.chars().count() <= 510);
}
#[tokio::test]
async fn large_chunk_with_many_events_does_not_overflow() {
    let (tx, rx) = tokio::sync::mpsc::channel(1);
    let transport = Arc::new(LiveStream(Mutex::new(Some(rx))));
    let driver = OpenAiDriver::new(transport, Arc::new(SystemClock));
    let mut s = driver
        .open_session(config(Vendor::OpenAi), Arc::new(Client))
        .await
        .unwrap();
    let chunk = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"x\"}\n\n".repeat(1500);
    tx.send(Ok(Bytes::from(chunk))).await.unwrap();
    drop(tx);
    let result = s
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    assert_eq!(result.result_text.len(), 1500);
}

#[tokio::test]
async fn vendor_stop_reasons_are_canonical() {
    for (vendor, stream, expected) in [
        (
            Vendor::OpenAi,
            "data: {\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            "end_turn",
        ),
        (
            Vendor::OpenAi,
            "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}\n\n",
            "max_tokens",
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
            "end_turn",
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n",
            "max_tokens",
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}\n\n",
            "refusal",
        ),
        (
            Vendor::Gemini,
            "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n",
            "end_turn",
        ),
        (
            Vendor::Gemini,
            "data: {\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}\n\n",
            "max_tokens",
        ),
        (
            Vendor::Gemini,
            "data: {\"candidates\":[{\"finishReason\":\"SAFETY\"}]}\n\n",
            "refusal",
        ),
        (
            Vendor::OpenRouter,
            "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n",
            "end_turn",
        ),
        (
            Vendor::OpenRouter,
            "data: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n",
            "max_tokens",
        ),
        (
            Vendor::OpenRouter,
            "data: {\"choices\":[{\"finish_reason\":\"content_filter\"}]}\n\n",
            "refusal",
        ),
    ] {
        let mut s = session(vendor, mock(stream, 200, false), config(vendor)).await;
        let result = s
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap();
        assert_eq!(result.stop_reason, expected, "{vendor:?}");
    }
}

#[tokio::test]
async fn protocol_and_policy_preflight_precedes_credentials_and_io() {
    for vendor in [
        Vendor::OpenAi,
        Vendor::Anthropic,
        Vendor::Gemini,
        Vendor::OpenRouter,
        Vendor::CursorApi,
    ] {
        let m = mock("", 200, false);
        let mut cfg = config(vendor);
        cfg.protocol_version = "2.0".into();
        cfg.env.clear();
        let mut s = session(vendor, m.clone(), cfg).await;
        assert!(matches!(
            s.prompt(CancellationToken::new(), input(), &Sink::default())
                .await,
            Err(AgentError::UnsupportedProtocolVersion(_))
        ));
        assert!(m.requests.lock().unwrap().is_empty());
    }
    for (vendor, preset) in [
        (Vendor::OpenRouter, ToolPolicyPreset::NoTools),
        (Vendor::OpenRouter, ToolPolicyPreset::WebSearch),
        (Vendor::CursorApi, ToolPolicyPreset::WebSearch),
    ] {
        let m = mock("", 200, false);
        let mut cfg = config(vendor);
        cfg.tool_policy_preset = Some(preset);
        cfg.env.clear();
        let mut s = session(vendor, m.clone(), cfg).await;
        assert!(matches!(
            s.prompt(CancellationToken::new(), input(), &Sink::default())
                .await,
            Err(AgentError::InvalidParams(_))
        ));
        assert!(m.requests.lock().unwrap().is_empty());
    }
    for vendor in [Vendor::OpenAi, Vendor::Anthropic, Vendor::Gemini] {
        let m = mock("", 200, false);
        let mut cfg = config(vendor);
        cfg.web_search = true;
        cfg.tool_policy_preset = Some(ToolPolicyPreset::NoTools);
        let mut s = session(vendor, m.clone(), cfg).await;
        s.prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap();
        let reqs = m.requests.lock().unwrap();
        let body: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
        assert!(body.get("tools").is_none(), "{vendor:?}: {body}");
    }
    let m = mock("", 200, false);
    let mut cfg = config(Vendor::OpenRouter);
    cfg.web_search = true;
    let mut s = session(Vendor::OpenRouter, m.clone(), cfg).await;
    s.prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    let reqs = m.requests.lock().unwrap();
    let body: serde_json::Value = serde_json::from_slice(&reqs[0].body).unwrap();
    assert_eq!(body["plugins"][0]["id"], "web");
}

#[tokio::test]
async fn streaming_provider_errors_are_redacted_and_preserve_openai_session() {
    for (vendor, stream) in [
        (
            Vendor::OpenAi,
            "data: {\"type\":\"response.failed\",\"response\":{\"id\":\"failed-id\",\"status\":\"failed\",\"error\":{\"message\":\"secret-token failed\"}}}\n\n",
        ),
        (
            Vendor::OpenAi,
            "data: {\"type\":\"error\",\"message\":\"secret-token failed\"}\n\n",
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"error\",\"error\":{\"message\":\"secret-token failed\"}}\n\n",
        ),
        (
            Vendor::Gemini,
            "data: {\"error\":{\"message\":\"secret-token failed\"}}\n\n",
        ),
        (
            Vendor::OpenRouter,
            "data: {\"error\":{\"message\":\"secret-token failed\"}}\n\n",
        ),
    ] {
        let m = mock(stream, 200, false);
        let mut cfg = config(vendor);
        cfg.vendor_session_id = Some("old-id".into());
        let mut s = session(vendor, m.clone(), cfg).await;
        for _ in 0..2 {
            let err = s
                .prompt(CancellationToken::new(), input(), &Sink::default())
                .await
                .unwrap_err();
            let AgentError::Transport {
                code,
                message,
                unknown_outcome,
            } = err
            else {
                panic!("unexpected error");
            };
            assert_eq!(code, -32010);
            assert!(unknown_outcome);
            assert!(!message.contains("secret-token"));
            assert!(message.contains("[REDACTED]"));
            assert!(message.chars().count() <= 500);
        }
        if vendor == Vendor::OpenAi {
            let reqs = m.requests.lock().unwrap();
            for req in reqs.iter() {
                let body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
                assert_eq!(body["previous_response_id"], "old-id");
            }
        }
    }
}

#[tokio::test]
async fn provider_error_paths_suppress_colliding_secret() {
    for (vendor, body, status, fail) in [
        (Vendor::CursorApi, "before REDACTED after", 400, false),
        (
            Vendor::OpenAi,
            "data: {\"type\":\"error\",\"message\":\"before REDACTED after\"}\n\n",
            200,
            false,
        ),
        (Vendor::CursorApi, "", 200, true),
    ] {
        let mut cfg = config(vendor);
        cfg.env.insert(
            vendor.default_api_key_env().unwrap().into(),
            "REDACTED".into(),
        );
        let mut s = session(vendor, mock(body, status, fail), cfg).await;
        let err = s
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap_err();
        match err {
            AgentError::Transport { message, .. } => {
                assert!(!message.contains("REDACTED"), "{message}")
            }
            other => panic!("unexpected error: {other:?}"),
        }
    }
}
