//! Vendor credentials only travel to admitted destinations.
use noko_ai_agents::{
    core::*,
    driver::{
        httpturn::{HttpRequest, HttpxTransport, LoopbackHttpxTransport, StreamingHttpTransport},
        openai::OpenAiDriver,
    },
    executor::*,
};
use noko_clock::SystemClock;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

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

async fn server() -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200).set_body_raw("data: [DONE]\n\n", "text/event-stream"),
        )
        .mount(&server)
        .await;
    server
}

async fn prompt(
    transport: Arc<dyn StreamingHttpTransport>,
    base_url: String,
) -> Result<TurnResult, AgentError> {
    let config = SessionConfig {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        model: Some("fixture-model".into()),
        system_prompt: None,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env: EnvMap::from([("OPENAI_API_KEY".into(), "fixture-key".into())]),
        extra_env: Default::default(),
        base_url: Some(base_url),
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
    };
    let mut session = OpenAiDriver::new(transport, Arc::new(SystemClock))
        .open_session(config, Arc::new(Client))
        .await?;
    let input = TurnInput {
        prompt: "hello".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    session.prompt(CancellationToken::new(), input, &Sink).await
}

#[tokio::test]
async fn default_transport_never_sends_the_key_to_loopback() {
    let server = server().await;
    let error = prompt(Arc::new(HttpxTransport::new()), server.uri())
        .await
        .unwrap_err();
    assert!(matches!(error, AgentError::InvalidParams(_)), "{error}");
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn host_opt_in_reaches_loopback() {
    let server = server().await;
    prompt(Arc::new(LoopbackHttpxTransport), server.uri())
        .await
        .unwrap();
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn public_destination_is_enforced_at_connect_time() {
    // A name or address that resolves outside the destination class must be
    // stopped by the transport even if the URL passed admission.
    use noko_ai_agents::driver::httpturn::{Destination, TransportFailure};
    let server = server().await;
    let request = HttpRequest {
        method: http::Method::POST,
        url: server.uri(),
        headers: Default::default(),
        body: Default::default(),
        timeout: None,
    };
    let result = HttpxTransport::new()
        .send_buffered_to(
            request,
            Destination::Public,
            1024,
            &CancellationToken::new(),
        )
        .await;
    assert!(matches!(
        result,
        Err(TransportFailure::Transport {
            bytes_written: false,
            ..
        })
    ));
    assert!(server.received_requests().await.unwrap().is_empty());
}
