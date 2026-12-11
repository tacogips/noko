use noko_ai_agents::{
    cli::{CliIo, run_with_executor},
    core::{AgentError, EnvMap, SessionConfig},
    driver::httpturn::HttpxTransport,
    executor::{BoxFuture, ClientHandle, Executor, Session},
};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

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
fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../../../testdata/openrouter-decisions/seed/{name}.json"
        )),
    )
    .unwrap()
}
fn request(kind: &str) -> Value {
    if kind == "extraction" {
        return json!({"model":"perplexity/pplx-decider-v1.3","state":"a東京😀!abcdef","fields":{"place":{"type":"text"},"items":{"type":"list","items":"text"}}});
    }
    let question = match kind {
        "choice" => json!({"type":"choice","criteria":{"yes":"Yes","no":"No"}}),
        "score" => json!({"type":"score","criteria":["low","high"]}),
        _ => json!({"type":"noul","instructions":"classify"}),
    };
    json!({"model":"perplexity/pplx-decider-v1.3","state":"context","questions":{"answer":question}})
}
fn args(server: &MockServer) -> Vec<String> {
    [
        "decide",
        "--provider",
        "openrouter",
        "--request-stdin",
        "true",
        "--test-loopback",
        "true",
        "--base-url",
        &format!("{}/api", server.uri()),
    ]
    .iter()
    .map(|s| (*s).into())
    .collect()
}
fn env() -> EnvMap {
    [("OPENROUTER_API_KEY".into(), "synthetic-credential".into())]
        .into_iter()
        .collect()
}
async fn run(args: Vec<String>, input: Value, env: EnvMap) -> (i32, String, String) {
    let (mut out, stdout) = tokio::io::duplex(65536);
    let (mut err, stderr) = tokio::io::duplex(65536);
    let io = CliIo {
        stdin: Box::new(std::io::Cursor::new(input.to_string().into_bytes())),
        stdout: Box::new(stdout),
        stderr: Box::new(stderr),
    };
    let code = run_with_executor(
        args,
        env,
        io,
        CancellationToken::new(),
        Arc::new(UnusedExecutor),
        Arc::new(HttpxTransport::new()),
        Arc::new(noko_clock::SystemClock),
    )
    .await;
    let mut output = String::new();
    let mut errors = String::new();
    out.read_to_string(&mut output).await.unwrap();
    err.read_to_string(&mut errors).await.unwrap();
    (code, output, errors)
}
#[tokio::test]
async fn seed_fixtures_dispatch_and_refusal_fails_closed() {
    for kind in ["noul", "choice", "score", "extraction", "refusal"] {
        let server = MockServer::start().await;
        let endpoint = if kind == "extraction" {
            "extractions"
        } else {
            "decisions"
        };
        Mock::given(method("POST"))
            .and(path(format!("/api/alpha/{endpoint}")))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(fixture(kind)))
            .expect(1)
            .mount(&server)
            .await;
        let mut argv = args(&server);
        if kind == "extraction" {
            argv.extend(["--route".into(), "extractions".into()]);
        }
        let (code, output, error) = run(argv, request(kind), env()).await;
        if kind == "refusal" {
            assert_eq!(code, 1);
            assert!(output.is_empty());
            assert_eq!(error, "refused: answer\n");
        } else {
            assert_eq!(code, 0, "{kind}: {error}");
            let value: Value = serde_json::from_str(&output).unwrap();
            assert!(value["answers"].is_object());
            assert_eq!(output.lines().count(), 1);
        }
    }
}
#[tokio::test]
async fn errors_are_stable_and_usage_is_rejected() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(402).set_body_bytes(fixture("error_402")))
        .expect(1)
        .mount(&server)
        .await;
    let (code, _, error) = run(args(&server), request("noul"), env()).await;
    assert_eq!(code, 1);
    assert_eq!(error, "insufficient credits\n");
    let (code, _, error) = run(args(&server), request("noul"), EnvMap::new()).await;
    assert_eq!(code, 1);
    assert_eq!(error, "missing credential\n");
    let mut unknown = args(&server);
    unknown.extend(["--unknown".into(), "true".into()]);
    assert_eq!(run(unknown, request("noul"), env()).await.0, 2);
    let mut remote = args(&server);
    *remote.last_mut().unwrap() = "http://example.com/api".into();
    assert_eq!(run(remote, request("noul"), env()).await.0, 2);
    let mut no_base = args(&server);
    no_base.truncate(7);
    assert_eq!(run(no_base, request("noul"), env()).await.0, 2);
}

#[tokio::test]
async fn oversized_stdin_is_rejected_before_dispatch() {
    let server = MockServer::start().await;
    let mut input = request("noul");
    input["state"] = json!("x".repeat(32 * 1024 * 1024));
    let (code, output, error) = run(args(&server), input, env()).await;
    assert_eq!(code, 2);
    assert!(output.is_empty());
    assert_eq!(error, "UsageError: invalid or oversized typed request\n");
    assert!(server.received_requests().await.unwrap().is_empty());
}
