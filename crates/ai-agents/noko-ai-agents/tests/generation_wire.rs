//! Production HTTP generation contracts exercised only against synthetic loopback servers.
use noko_ai_agents::{
    core::*,
    driver::{
        anthropic::AnthropicDriver, cursorapi::CursorApiDriver, gemini::GeminiDriver,
        httpturn::LoopbackHttpxTransport, openai::OpenAiDriver, openrouter::OpenRouterDriver,
    },
    executor::*,
};
use noko_clock::SystemClock;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const KEY: &str = "fixture-key";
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
fn config(vendor: Vendor, base: String) -> SessionConfig {
    SessionConfig {
        vendor,
        protocol_version: "1.0".into(),
        model: Some("fixture-model".into()),
        system_prompt: Some("fixture system".into()),
        working_dir: None,
        executable: None,
        arguments: vec![],
        env: EnvMap::from([("FIXTURE_KEY".into(), KEY.into())]),
        extra_env: Default::default(),
        base_url: Some(base),
        provider_name: None,
        api_key_env: Some("FIXTURE_KEY".into()),
        effort: None,
        web_search: vendor != Vendor::CursorApi,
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
fn driver(vendor: Vendor) -> Box<dyn Executor> {
    let transport = Arc::new(LoopbackHttpxTransport);
    let clock = Arc::new(SystemClock);
    match vendor {
        Vendor::OpenAi => Box::new(OpenAiDriver::new(transport, clock)),
        Vendor::Anthropic => Box::new(AnthropicDriver::new(transport, clock)),
        Vendor::Gemini => Box::new(GeminiDriver::new(transport, clock)),
        Vendor::OpenRouter => Box::new(OpenRouterDriver::new(transport, clock)),
        Vendor::CursorApi => Box::new(CursorApiDriver::new(transport, clock)),
        _ => panic!("unsupported fixture vendor"),
    }
}
async fn exercise(
    vendor: Vendor,
    endpoint: &str,
    response: ResponseTemplate,
    expected: Value,
) -> Result<TurnResult, AgentError> {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path(endpoint))
        .respond_with(response)
        .expect(1)
        .mount(&server)
        .await;
    let mut session = driver(vendor)
        .open_session(
            config(vendor, format!("{}/v1", server.uri())),
            Arc::new(Client),
        )
        .await
        .unwrap();
    let result = session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "fixture prompt".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink,
        )
        .await;
    let requests = server.received_requests().await.unwrap();
    let [request] = requests.as_slice() else {
        panic!("expected one request")
    };
    assert_eq!(
        request
            .headers
            .get("content-type")
            .unwrap()
            .to_str()
            .unwrap(),
        "application/json"
    );
    assert!(!request.headers.contains_key("cookie"));
    let body: Value = serde_json::from_slice(&request.body).unwrap();
    assert_eq!(body, expected);
    match vendor {
        Vendor::Gemini => {
            assert_eq!(
                request.url.query_pairs().collect::<Vec<_>>(),
                vec![("alt".into(), "sse".into())]
            );
            assert_eq!(
                request
                    .headers
                    .get("x-goog-api-key")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                KEY
            );
            assert!(!request.headers.contains_key("authorization"));
            assert!(!request.headers.contains_key("x-api-key"));
        }
        Vendor::Anthropic => {
            assert!(request.url.query().is_none());
            assert_eq!(
                request.headers.get("x-api-key").unwrap().to_str().unwrap(),
                KEY
            );
            assert_eq!(
                request
                    .headers
                    .get("anthropic-version")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                "2023-06-01"
            );
            assert!(!request.headers.contains_key("authorization"));
        }
        _ => {
            assert!(request.url.query().is_none());
            let auth = if vendor == Vendor::CursorApi {
                "Basic Zml4dHVyZS1rZXk6".to_owned()
            } else {
                format!("Bearer {KEY}")
            };
            assert_eq!(
                request
                    .headers
                    .get("authorization")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                auth
            );
            assert!(!request.headers.contains_key("x-api-key"));
        }
    }
    result
}
fn cases() -> Vec<(Vendor, &'static str, Value, &'static str)> {
    vec![
        (
            Vendor::OpenAi,
            "/v1/responses",
            json!({"model":"fixture-model","input":[{"role":"user","content":[{"type":"input_text","text":"fixture prompt"}]}],"stream":true,"instructions":"fixture system","tools":[{"type":"web_search"}]}),
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"synthetic result\"}\n\n",
        ),
        (
            Vendor::Anthropic,
            "/v1/messages",
            json!({"model":"fixture-model","messages":[{"role":"user","content":[{"type":"text","text":"fixture prompt"}]}],"max_tokens":4096,"stream":true,"system":"fixture system","tools":[{"type":"web_search_20250305","name":"web_search"}]}),
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"synthetic result\"}}\n\n",
        ),
        (
            Vendor::Gemini,
            "/v1/models/fixture-model:streamGenerateContent",
            json!({"contents":[{"role":"user","parts":[{"text":"fixture prompt"}]}],"systemInstruction":{"parts":[{"text":"fixture system"}]},"tools":[{"google_search":{}}]}),
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"synthetic result\"}]}}]}\n\n",
        ),
        (
            Vendor::OpenRouter,
            "/v1/chat/completions",
            json!({"model":"fixture-model","messages":[{"role":"system","content":"fixture system"},{"role":"user","content":[{"type":"text","text":"fixture prompt"}]}],"stream":true,"stream_options":{"include_usage":true},"usage":{"include":true},"plugins":[{"id":"web"}]}),
            "data: {\"choices\":[{\"delta\":{\"content\":\"synthetic result\"}}]}\n\n",
        ),
        (
            Vendor::CursorApi,
            "/v1/agents",
            json!({"model":"fixture-model","prompt":{"text":"fixture prompt"}}),
            "{\"id\":\"synthetic-id\",\"result\":\"synthetic result\"}",
        ),
    ]
}
#[tokio::test]
async fn generation_requests_and_success_responses() {
    for (vendor, endpoint, expected, body) in cases() {
        let result = exercise(
            vendor,
            endpoint,
            ResponseTemplate::new(200).set_body_string(body),
            expected,
        )
        .await
        .unwrap();
        assert_eq!(result.result_text, "synthetic result");
    }
}
#[tokio::test]
async fn generation_provider_errors_are_reported_and_redacted() {
    for (vendor, endpoint, expected, _) in cases() {
        let result = exercise(
            vendor,
            endpoint,
            ResponseTemplate::new(429).set_body_string(format!("provider rejected {KEY}")),
            expected,
        )
        .await;
        let error = result.unwrap_err();
        match error {
            AgentError::Transport {
                message,
                unknown_outcome,
                ..
            } => {
                assert!(message.contains("429"));
                assert!(!message.contains(KEY));
                assert!(!unknown_outcome);
            }
            other => panic!("unexpected error: {other:?}"),
        }
    }
}
