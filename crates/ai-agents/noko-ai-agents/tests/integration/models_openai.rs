//! Wire contracts and explicitly enabled readiness for OpenAI model discovery.

use std::time::Duration;

use noko_ai_agents::{
    core::{AgentError, EnvMap, Vendor},
    driver::httpturn::HttpxTransport,
    utilities::models::{ListModelsRequest, ModelInfo, PricingMode, list_models},
};
use noko_clock::SystemClock;
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

const TEST_KEY_ENV: &str = "NOKO_TEST_OPENAI_API_KEY";
const FIXTURE_KEY: &str = "fixture-openai-model-list-key";

fn request(base_url: Option<String>, key: String) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        base_url,
        api_key_env: Some(TEST_KEY_ENV.into()),
        pricing_mode: PricingMode::Off,
        env: EnvMap::from([(TEST_KEY_ENV.into(), key)]),
    }
}

async fn list_fixture(
    server: &MockServer,
    response: ResponseTemplate,
) -> Result<Vec<ModelInfo>, AgentError> {
    Mock::given(method("GET"))
        .and(path("/v1/models"))
        .and(header(
            "authorization",
            "Bearer fixture-openai-model-list-key",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let result = list_models(
        request(Some(format!("{}/v1", server.uri())), FIXTURE_KEY.into()),
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;

    let requests = server.received_requests().await.expect("fixture requests");
    let [wire_request] = requests.as_slice() else {
        panic!("expected exactly one OpenAI model listing request");
    };
    assert!(wire_request.url.query().is_none());
    assert!(wire_request.body.is_empty());
    assert!(!wire_request.headers.contains_key("cookie"));
    result
}

#[tokio::test]
async fn openai_model_listing_projects_native_ids_in_order() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "object": "list",
        "data": [
            {"id": "fixture-kite-sketch", "object": "model", "created": 101, "owned_by": "fixture-kite-lab"},
            {"id": 42, "object": "model", "created": 102, "owned_by": "fixture-kite-lab"},
            {"object": "model", "created": 103, "owned_by": "fixture-kite-lab"},
            {"id": "fixture-kite-flight", "object": "model", "created": 104, "owned_by": "fixture-kite-lab"}
        ]
    }));
    let models = list_fixture(&server, response)
        .await
        .expect("parse fixture model listing");

    assert_eq!(
        models
            .iter()
            .map(|model| model.id.as_str())
            .collect::<Vec<_>>(),
        ["fixture-kite-sketch", "fixture-kite-flight"]
    );
    assert!(models.iter().all(|model| {
        model.display_name.is_none() && model.context_window.is_none() && model.pricing.is_none()
    }));
}

#[tokio::test]
async fn openai_model_listing_reports_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "error": {"message": "Synthetic quota message", "type": "rate_limit_error", "code": "rate_limit_exceeded"}
        }));
    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Protocol {code: -32010, message})
            if message == "model listing HTTP status 429"
    ));
}

#[tokio::test]
async fn openai_model_listing_refuses_redirects_without_replaying_credentials() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(307)
        .insert_header("location", format!("{}/unexpected-follow", server.uri()));
    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Transport {code: -32010, message, unknown_outcome: false})
            if message == "model listing transport failed"
    ));
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_OPENAI=1 and a dedicated OpenAI test project API key"]
async fn live_openai_model_listing() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_OPENAI").as_deref() == Ok("1"),
        "live OpenAI test requires NOKO_TEST_LIVE_OPENAI=1"
    );
    let key = std::env::var(TEST_KEY_ENV)
        .unwrap_or_else(|_| panic!("live OpenAI test requires NOKO_TEST_OPENAI_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_OPENAI_API_KEY must contain a nonempty API key"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = HttpxTransport::new();
    let models = tokio::time::timeout(
        Duration::from_secs(15),
        list_models(request(None, key), &transport, &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live OpenAI model listing timed out"))
    .unwrap_or_else(|_| panic!("live OpenAI model listing could not be verified"));
    assert!(
        !models.is_empty() && models.iter().all(|model| !model.id.trim().is_empty()),
        "live OpenAI returned an unexpected model listing shape"
    );
}
