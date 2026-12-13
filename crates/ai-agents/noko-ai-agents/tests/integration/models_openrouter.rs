//! Wire contracts and explicitly enabled readiness for OpenRouter model discovery.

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

const TEST_KEY_ENV: &str = "NOKO_TEST_OPENROUTER_API_KEY";
const FIXTURE_KEY: &str = "fixture-openrouter-models-key";

fn request(base_url: Option<String>, key: String) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::OpenRouter,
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
        .and(path("/api/v1/models"))
        .and(header(
            "authorization",
            "Bearer fixture-openrouter-models-key",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let base = format!("{}/api/v1", server.uri());
    let result = list_models(
        request(Some(base), FIXTURE_KEY.into()),
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;

    let requests = server
        .received_requests()
        .await
        .expect("fixture wire requests");
    let [wire_request] = requests.as_slice() else {
        panic!("expected a single model listing request");
    };
    assert!(wire_request.url.query().is_none());
    assert!(wire_request.body.is_empty());
    assert!(!wire_request.headers.contains_key("cookie"));
    result
}

#[tokio::test]
async fn openrouter_model_listing_projects_native_fields_and_filters_bad_ids() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "data": [
            {
                "id": "fixture-labs/kite-small",
                "name": "Kite Small",
                "context_length": 8192,
                "description": "Invented model for a paper kite fixture.",
                "architecture": {"input_modalities": ["text"], "output_modalities": ["text"]},
                "pricing": {"prompt": "0.00001", "completion": "0.00002"}
            },
            {"name": "Display name without a model ID"},
            {"id": " ", "name": "Blank ID"},
            {"id": 42, "name": "Numeric ID"},
            {"id": "fixture-labs/kite-large", "display_name": "Kite Large", "context_window": 16384}
        ]
    }));

    assert_eq!(
        list_fixture(&server, response).await.unwrap(),
        [
            ModelInfo {
                id: "fixture-labs/kite-small".into(),
                display_name: Some("Kite Small".into()),
                context_window: Some(8192),
                pricing: None,
            },
            ModelInfo {
                id: "fixture-labs/kite-large".into(),
                display_name: Some("Kite Large".into()),
                context_window: Some(16384),
                pricing: None,
            },
        ]
    );
}

#[tokio::test]
async fn openrouter_model_listing_reports_rate_limit_without_a_second_attempt() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({"error": {"code": 429, "message": "Synthetic model quota detail"}}));

    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Protocol {code: -32010, message})
            if message == "model listing HTTP status 429"
    ));
}

#[tokio::test]
async fn openrouter_model_listing_refuses_redirects_without_a_second_attempt() {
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
#[ignore = "requires NOKO_TEST_LIVE_OPENROUTER=1 and a dedicated OpenRouter test key"]
async fn live_openrouter_model_listing() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_OPENROUTER").as_deref() == Ok("1"),
        "live OpenRouter test requires NOKO_TEST_LIVE_OPENROUTER=1"
    );
    let key = std::env::var(TEST_KEY_ENV)
        .unwrap_or_else(|_| panic!("live OpenRouter test requires NOKO_TEST_OPENROUTER_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_OPENROUTER_API_KEY must contain a nonempty API key"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = HttpxTransport::new();
    let models = tokio::time::timeout(
        Duration::from_secs(15),
        list_models(request(None, key), &transport, &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live OpenRouter model listing timed out"))
    .unwrap_or_else(|_| panic!("live OpenRouter model listing could not be verified"));

    assert!(
        models.iter().any(|model| {
            !model.id.trim().is_empty()
                && model
                    .display_name
                    .as_deref()
                    .is_some_and(|name| !name.trim().is_empty())
                && model.context_window.is_some_and(|limit| limit > 0)
        }),
        "live OpenRouter returned an unexpected model listing shape"
    );
}
