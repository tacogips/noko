//! Wire contracts and explicitly enabled readiness for Anthropic model discovery.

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

const TEST_KEY_ENV: &str = "NOKO_TEST_ANTHROPIC_API_KEY";
const FIXTURE_KEY: &str = "fixture-anthropic-model-list-key";

fn request(base_url: Option<String>, key: String) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::Anthropic,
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
        .and(header("x-api-key", FIXTURE_KEY))
        .and(header("anthropic-version", "2023-06-01"))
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
        panic!("expected exactly one Anthropic model listing request");
    };
    assert!(wire_request.url.query().is_none());
    assert!(wire_request.body.is_empty());
    assert!(!wire_request.headers.contains_key("cookie"));
    assert!(!wire_request.headers.contains_key("authorization"));
    result
}

#[tokio::test]
async fn anthropic_model_listing_projects_one_page_of_native_metadata() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "data": [
            {
                "id": "fixture-kite-sonnet",
                "type": "model",
                "display_name": "Kite Sonnet",
                "created_at": "2024-01-03T00:00:00Z",
                "max_input_tokens": 2048,
                "max_tokens": 512
            },
            {"id": 42, "type": "model", "display_name": "Invalid Model Identifier"},
            {
                "id": "fixture-kite-rhyme",
                "type": "model",
                "display_name": "Kite Rhyme",
                "created_at": "2024-01-02T00:00:00Z",
                "max_input_tokens": null,
                "max_tokens": 128
            }
        ],
        "first_id": "fixture-kite-sonnet",
        "last_id": "fixture-kite-rhyme",
        "has_more": true
    }));
    let models = list_fixture(&server, response)
        .await
        .expect("parse fixture model listing");

    assert_eq!(
        models,
        [
            ModelInfo {
                id: "fixture-kite-sonnet".into(),
                display_name: Some("Kite Sonnet".into()),
                context_window: Some(2048),
                pricing: None,
            },
            ModelInfo {
                id: "fixture-kite-rhyme".into(),
                display_name: Some("Kite Rhyme".into()),
                context_window: None,
                pricing: None,
            },
        ]
    );
}

#[tokio::test]
async fn anthropic_model_listing_reports_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "type": "error",
            "error": {"message": "Synthetic quota message", "type": "rate_limit_error"},
            "request_id": "fixture-anthropic-request"
        }));
    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Protocol {code: -32010, message})
            if message == "model listing HTTP status 429"
    ));
}

#[tokio::test]
async fn anthropic_model_listing_refuses_redirects_without_replaying_credentials() {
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
#[ignore = "requires NOKO_TEST_LIVE_ANTHROPIC=1 and a dedicated Anthropic test workspace API key"]
async fn live_anthropic_model_listing() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_ANTHROPIC").as_deref() == Ok("1"),
        "live Anthropic test requires NOKO_TEST_LIVE_ANTHROPIC=1"
    );
    let key = std::env::var(TEST_KEY_ENV)
        .unwrap_or_else(|_| panic!("live Anthropic test requires NOKO_TEST_ANTHROPIC_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_ANTHROPIC_API_KEY must contain a nonempty API key"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = HttpxTransport::new();
    let models = tokio::time::timeout(
        Duration::from_secs(15),
        list_models(request(None, key), &transport, &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live Anthropic model listing timed out"))
    .unwrap_or_else(|_| panic!("live Anthropic model listing could not be verified"));
    assert!(
        !models.is_empty()
            && models.iter().all(|model| !model.id.trim().is_empty())
            && models.iter().any(|model| model
                .display_name
                .as_deref()
                .is_some_and(|name| !name.trim().is_empty())),
        "live Anthropic returned an unexpected model listing shape"
    );
}
