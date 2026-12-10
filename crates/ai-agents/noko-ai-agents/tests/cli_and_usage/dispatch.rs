use bytes::Bytes;
use noko_ai_agents::{
    core::*,
    driver::{dispatch::MultiVendorExecutor, httpturn::*},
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
                    message: "secret-token".into(),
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
                    message: "secret-token".into(),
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
    if let Some(key) = vendor.default_api_key_env() {
        env.insert(key.into(), "secret-token".into());
    }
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
#[tokio::test]
async fn dispatches_http_vendors_to_their_protocols() {
    for (vendor, response, endpoint, expected_text) in [
        (
            Vendor::OpenAi,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\"}}\n\n",
            "/responses",
            Some("hi"),
        ),
        (
            Vendor::Anthropic,
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n",
            "/messages",
            Some("hi"),
        ),
        (
            Vendor::Gemini,
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]}}]}\n\n",
            ":streamGenerateContent",
            Some("hi"),
        ),
        (
            Vendor::OpenRouter,
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n",
            "/chat/completions",
            Some("hi"),
        ),
        (
            Vendor::CursorApi,
            "{\"id\":\"a1\",\"status\":\"RUNNING\"}",
            "/agents",
            None,
        ),
    ] {
        let transport = mock(response, 200, false);
        let executor = MultiVendorExecutor::new(transport.clone(), Arc::new(SystemClock));
        let mut session = executor
            .open_session(config(vendor), Arc::new(Client))
            .await
            .unwrap();
        let result = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap();
        if let Some(expected) = expected_text {
            assert_eq!(result.result_text, expected);
        }
        let requests = transport.requests.lock().unwrap();
        assert_eq!(requests.len(), 1, "{vendor:?}");
        assert!(
            requests[0].url.contains(endpoint),
            "{vendor:?}: {}",
            requests[0].url
        );
    }
}

#[cfg(unix)]
#[tokio::test]
async fn dispatches_cli_vendors_to_their_command_protocols() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("mock");
    let capture = dir.path().join("capture");
    std::fs::write(&script, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$OUT\"\n/bin/cat >> \"$OUT\"\nprintf '%s\\n' '{\"type\":\"result\",\"event\":\"result\",\"result\":\"ok\",\"session_id\":\"id1\",\"conversation_id\":\"id1\"}'\n").unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    for (vendor, expected) in [
        (Vendor::ClaudeCode, "--include-partial-messages\n"),
        (Vendor::Cursor, "--\nhello\n"),
        (Vendor::Antigravity, "-p=hello\n"),
    ] {
        let mut cfg = config(vendor);
        cfg.executable = Some(script.to_string_lossy().into_owned());
        cfg.env
            .insert("OUT".into(), capture.to_string_lossy().into_owned());
        let executor = MultiVendorExecutor::new(mock("", 200, false), Arc::new(SystemClock));
        let mut session = executor.open_session(cfg, Arc::new(Client)).await.unwrap();
        let result = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap();
        assert_eq!(result.result_text, "ok");
        let args = std::fs::read_to_string(&capture).unwrap();
        assert!(args.contains(expected), "{vendor:?}: {args}");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn dispatches_codex_to_stdio_app_server() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("codex");
    let capture = dir.path().join("arguments");
    std::fs::write(
        &script,
        r##"#!/bin/sh
printf '%s\n' "$@" > "$OUT"
IFS= read -r init || exit 10
case "$init" in *'"method":"initialize"'*) ;; *) exit 11;; esac
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 12
case "$initialized" in *'"method":"initialized"'*) ;; *) exit 13;; esac
IFS= read -r thread || exit 14
case "$thread" in *'"method":"thread/start"'*) ;; *) exit 15;; esac
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 16
case "$turn" in *'"method":"turn/start"'*) ;; *) exit 17;; esac
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"item/agentMessage/delta","params":{"delta":"hello"}}'
printf '%s\n' '{"method":"turn/completed","params":{"turn":{"id":"turn-1","status":"completed"}}}'
while IFS= read -r ignored; do :; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut cfg = config(Vendor::Codex);
    cfg.model = None;
    cfg.executable = Some(script.to_string_lossy().into_owned());
    cfg.env
        .insert("OUT".into(), capture.to_string_lossy().into_owned());
    let executor = MultiVendorExecutor::new(mock("", 200, false), Arc::new(SystemClock));
    let mut session = executor.open_session(cfg, Arc::new(Client)).await.unwrap();
    let sink = Sink::default();
    let result = session
        .prompt(CancellationToken::new(), input(), &sink)
        .await
        .unwrap();
    assert_eq!(result.result_text, "hello");
    assert!(
        sink.0
            .lock()
            .unwrap()
            .iter()
            .any(|e| matches!(e, AgentEvent::TextDelta(text) if text == "hello"))
    );
    assert!(
        std::fs::read_to_string(capture)
            .unwrap()
            .lines()
            .any(|arg| arg == "app-server")
    );
    session.close().await.unwrap();
}
