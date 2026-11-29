#![cfg(unix)]
use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, EnvMap, SessionConfig},
    driver::httpturn::{
        BufferedHttpResponse, HttpRequest, StreamingHttpResponse, StreamingHttpTransport,
        TransportFailure,
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

struct UnusedExecutor;
impl Executor for UnusedExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async { Err(AgentError::Internal("unexpected session".into())) })
    }
}
#[derive(Default)]
struct MockHttp(Mutex<Vec<HttpRequest>>);
impl StreamingHttpTransport for MockHttp {
    fn send_buffered<'a>(
        &'a self,
        request: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let body = if request.url.ends_with("/models") {
                r#"{"data":[{"id":"example"}]}"#
            } else if request.url.ends_with("/audio/transcriptions") {
                r#"{"text":"spoken words"}"#
            } else if request.url.ends_with("/decisions") {
                r#"{"value":"yes"}"#
            } else {
                r#"{}"#
            };
            self.0.lock().unwrap().push(request);
            Ok(BufferedHttpResponse {
                status: 200,
                headers: Default::default(),
                body: body.as_bytes().to_vec(),
            })
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async { Err(TransportFailure::Cancelled) })
    }
}
async fn run(args: &[&str], env: EnvMap, http: Arc<MockHttp>) -> (i32, String, String) {
    let (mut out_read, out_write) = tokio::io::duplex(1024 * 1024);
    let (mut err_read, err_write) = tokio::io::duplex(1024 * 1024);
    let io = CliIo {
        stdin: Box::new(tokio::io::empty()),
        stdout: Box::new(out_write),
        stderr: Box::new(err_write),
    };
    let code = tokio::time::timeout(
        Duration::from_secs(10),
        run_with_executor(
            args.iter().map(|s| (*s).into()).collect(),
            env,
            io,
            CancellationToken::new(),
            Arc::new(UnusedExecutor),
            http,
            Arc::new(noko_clock::SystemClock),
        ),
    )
    .await
    .unwrap();
    let mut out = String::new();
    let mut err = String::new();
    out_read.read_to_string(&mut out).await.unwrap();
    err_read.read_to_string(&mut err).await.unwrap();
    (code, out, err)
}
#[tokio::test]
async fn server_eof_and_readiness_use_injected_environment() {
    let http = Arc::new(MockHttp::default());
    let (code, _, err) = run(&["server"], EnvMap::new(), http.clone()).await;
    assert_eq!(code, 0, "{err}");
    let mut env = EnvMap::new();
    env.insert("OPENAI_API_KEY".into(), "test-key".into());
    let (code, out, _) = run(&["readiness", "--vendor", "openai"], env, http.clone()).await;
    assert_eq!((code, out.as_str()), (0, "ready\n"));
    let (code, out, _) = run(&["readiness", "--vendor", "openai"], EnvMap::new(), http).await;
    assert_eq!((code, out.as_str()), (1, "unavailable\n"));
}
#[tokio::test]
async fn utility_commands_use_injected_http_transport() {
    let dir = tempfile::tempdir().unwrap();
    let audio = dir.path().join("audio.wav");
    std::fs::write(&audio, b"audio").unwrap();
    let audio = audio.to_str().unwrap();
    let http = Arc::new(MockHttp::default());
    let mut env = EnvMap::new();
    env.insert("OPENAI_API_KEY".into(), "test-key".into());
    let (code, out, err) = run(
        &["models", "--vendor", "openai", "--pricing", "off"],
        env.clone(),
        http.clone(),
    )
    .await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&out).unwrap()[0]["id"],
        "example"
    );
    let (code, out, err) = run(
        &["transcribe", "--vendor", "openai", "--audio", audio],
        env.clone(),
        http.clone(),
    )
    .await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&out).unwrap()["text"],
        "spoken words"
    );
    let (code, out, err) = run(
        &[
            "decide",
            "--model",
            "example",
            "--prompt",
            "choose",
            "--kind",
            "choice",
            "--options",
            "yes,no",
        ],
        env,
        http.clone(),
    )
    .await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&out).unwrap(),
        "yes"
    );
    let requests = http.0.lock().unwrap();
    assert_eq!(requests.len(), 3);
    let body: serde_json::Value = serde_json::from_slice(&requests[2].body).unwrap();
    assert_eq!(body["kind"]["type"], "choice");
}
#[tokio::test]
async fn usage_command_calls_vendor_stdio_and_rejects_invalid_options() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude");
    std::fs::write(&path, "#!/bin/sh\nIFS= read -r request\ncase \"$request\" in *get_usage*) ;; *) exit 4;; esac\nprintf '%s\\n' '{\"type\":\"control_response\",\"response\":{\"windows\":[{\"minutes\":300,\"utilization\":25}]}}'\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let http = Arc::new(MockHttp::default());
    let (code, out, err) = run(
        &[
            "subscription-usage",
            "--vendor",
            "claude-code",
            "--executable",
            path.to_str().unwrap(),
        ],
        EnvMap::new(),
        http.clone(),
    )
    .await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&out).unwrap()["windows"][0]["kind"],
        "fiveHour"
    );
    let (code, _, _) = run(
        &["models", "--vendor", "openai", "--unknown", "value"],
        EnvMap::new(),
        http.clone(),
    )
    .await;
    assert_eq!(code, 2);
    assert!(http.0.lock().unwrap().is_empty());
}
