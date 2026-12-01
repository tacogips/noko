//! Synthetic loopback checks of decisions and the fixed LiteLLM pricing origin.
use noko_ai_agents::{
    core::{AgentError, EnvMap, RetryPolicy, Vendor},
    driver::httpturn::{
        BufferedHttpResponse, HttpRequest, HttpxTransport, StreamingHttpResponse,
        StreamingHttpTransport, TransportFailure,
    },
    executor::BoxFuture,
    utilities::{
        decisions::{DecisionKind, DecisionRequest, decide},
        models::{ListModelsRequest, PricingMode, list_models},
    },
};
use noko_clock::SystemClock;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const PRICING: &str =
    "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json";
const PATH: &str = "/BerriAI/litellm/main/model_prices_and_context_window.json";

// Only the exact production pricing URL can be rewritten, and only to the test server.
struct LoopbackPricing {
    origin: String,
    inner: HttpxTransport,
    pricing_origin: String,
}
impl LoopbackPricing {
    fn new(server: &MockServer) -> Self {
        let origin = server.uri();
        let parsed = url::Url::parse(&origin).unwrap();
        assert_eq!(parsed.scheme(), "http");
        assert_eq!(parsed.host_str(), Some("127.0.0.1"));
        Self {
            pricing_origin: origin.clone(),
            origin,
            inner: HttpxTransport::new(),
        }
    }
}
impl StreamingHttpTransport for LoopbackPricing {
    fn send_buffered<'a>(
        &'a self,
        mut req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        assert_eq!(limit, 67_108_864);
        if req.url == PRICING {
            assert!(req.headers.is_empty());
            assert!(req.body.is_empty());
            req.url = format!("{}{PATH}", self.pricing_origin);
        } else {
            assert_eq!(req.url, format!("{}/v1/models", self.origin));
        }
        self.inner.send_buffered(req, limit, cancel)
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async { panic!("unexpected streaming request") })
    }
}
fn decision(server: &MockServer) -> DecisionRequest {
    DecisionRequest {
        protocol_version: "1.0".into(),
        model: "synthetic-model".into(),
        prompt: "synthetic prompt".into(),
        kind: DecisionKind::Choice {
            options: vec!["a".into(), "b".into()],
        },
        base_url: Some(format!("{}/v1/", server.uri())),
        api_key_env: Some("FIXTURE_KEY".into()),
        safe_method: false,
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        env: EnvMap::from([("FIXTURE_KEY".into(), "synthetic-key".into())]),
    }
}
fn models(server: &MockServer) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        base_url: Some(format!("{}/v1", server.uri())),
        api_key_env: Some("FIXTURE_KEY".into()),
        pricing_mode: PricingMode::Auto,
        env: EnvMap::from([("FIXTURE_KEY".into(), "synthetic-key".into())]),
    }
}
#[tokio::test]
async fn decisions_wire_shape_and_failures() {
    for (response, expected) in [
        (
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"value":"a"})),
            0,
        ),
        (
            ResponseTemplate::new(200).set_body_raw("invalid", "application/json"),
            1,
        ),
        (
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"value":"outside"})),
            1,
        ),
        (ResponseTemplate::new(429), 2),
        (
            ResponseTemplate::new(307).insert_header("location", "/follow"),
            3,
        ),
        (
            ResponseTemplate::new(200).set_body_raw(vec![b'x'; 67_108_865], "application/json"),
            3,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1/decisions"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let result = decide(
            decision(&server),
            &HttpxTransport::new(),
            &SystemClock,
            &CancellationToken::new(),
        )
        .await;
        match expected {
            0 => assert_eq!(result.unwrap().value, "a"),
            1 => assert!(matches!(
                result,
                Err(AgentError::Protocol { code: -32031, .. })
            )),
            2 => assert!(
                matches!(result, Err(AgentError::Transport { code: -32010, unknown_outcome: false, ref message }) if message == "decision HTTP status 429")
            ),
            3 => assert!(
                matches!(result, Err(AgentError::Transport { code: -32010, unknown_outcome: false, ref message }) if message == "decision transport failed")
            ),
            _ => unreachable!(),
        }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        let request = &requests[0];
        assert!(request.url.query().is_none());
        assert_eq!(
            request.headers.get("authorization").unwrap(),
            "Bearer synthetic-key"
        );
        assert_eq!(
            request.headers.get("content-type").unwrap(),
            "application/json"
        );
        assert!(!request.headers.contains_key("cookie"));
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&request.body).unwrap(),
            serde_json::json!({"model":"synthetic-model", "prompt":"synthetic prompt", "kind":{"type":"choice", "options":["a","b"]}})
        );
    }
}
#[tokio::test]
async fn pricing_wire_shape_and_failures() {
    for (response, succeeds) in [
        (ResponseTemplate::new(200).set_body_json(serde_json::json!({"synthetic-model":{"input_cost_per_token":0.000001,"output_cost_per_token":0.000002}})), true),
        (ResponseTemplate::new(200).set_body_raw("invalid", "application/json"), false),
        (ResponseTemplate::new(503), false),
        (ResponseTemplate::new(302).insert_header("location", "/follow"), false),
        (ResponseTemplate::new(200).set_body_raw(vec![b'x'; 67_108_865], "application/json"), false),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/v1/models")).respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"data":[{"id":"synthetic-model"}]}))).expect(1).mount(&server).await;
        Mock::given(method("GET")).and(path(PATH)).respond_with(response).expect(1).mount(&server).await;
        let result = list_models(models(&server), &LoopbackPricing::new(&server), &SystemClock, &CancellationToken::new()).await.unwrap();
        assert_eq!(result[0].pricing.is_some(), succeeds);
        if succeeds { assert_eq!(result[0].pricing.as_ref().unwrap().input_per_million_usd, 1.0); assert_eq!(result[0].pricing.as_ref().unwrap().source, "litellm"); }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 2);
        for request in requests {
            assert!(request.url.query().is_none());
            assert!(request.body.is_empty());
            assert!(!request.headers.contains_key("cookie"));
            if request.url.path() == PATH { assert!(!request.headers.contains_key("authorization")); } else { assert_eq!(request.headers.get("authorization").unwrap(), "Bearer synthetic-key"); }
        }
    }
}

#[tokio::test]
async fn decisions_without_credentials_and_cancelled_transport() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/decisions"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"value":"a"})))
        .expect(1)
        .mount(&server)
        .await;
    let mut request = decision(&server);
    request.env = EnvMap::default();
    decide(
        request.clone(),
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    assert!(!requests[0].headers.contains_key("authorization"));
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        decide(request, &HttpxTransport::new(), &SystemClock, &cancel).await,
        Err(AgentError::Transport { code: -32010, unknown_outcome: false, ref message }) if message == "decision transport failed"
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn pricing_connection_close_falls_back_without_external_io() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v1/models"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"data":[{"id":"synthetic-model"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let closer = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        drop(socket);
    });
    let mut transport = LoopbackPricing::new(&server);
    transport.pricing_origin = format!("http://{address}");
    let result = list_models(
        models(&server),
        &transport,
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    closer.await.unwrap();
    assert_eq!(result.len(), 1);
    assert!(result[0].pricing.is_none());
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
