//! Wire contracts and explicitly enabled readiness for Gemini model discovery.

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

const TEST_KEY_ENV: &str = "NOKO_TEST_GEMINI_API_KEY";
const FIXTURE_KEY: &str = "fixture-gemini-model-list-key";

fn request(base_url: Option<String>, key: String) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::Gemini,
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
        .and(path("/v1beta/models"))
        .and(header("x-goog-api-key", FIXTURE_KEY))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let result = list_models(
        request(Some(format!("{}/v1beta", server.uri())), FIXTURE_KEY.into()),
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;

    let requests = server.received_requests().await.expect("fixture requests");
    let [wire_request] = requests.as_slice() else {
        panic!("expected exactly one Gemini model listing request");
    };
    assert!(wire_request.url.query().is_none());
    assert!(wire_request.body.is_empty());
    assert!(!wire_request.headers.contains_key("cookie"));
    assert!(!wire_request.headers.contains_key("authorization"));
    assert!(!wire_request.headers.contains_key("x-api-key"));
    result
}

#[tokio::test]
async fn gemini_model_listing_projects_native_names_and_input_limits_for_one_page() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "models": [
            {
                "name": "models/fixture-kite-sketch-001",
                "baseModelId": "fixture-kite-sketch",
                "version": "001",
                "displayName": "Kite Sketch",
                "description": "Invented image model for a kite workshop.",
                "inputTokenLimit": 4096,
                "outputTokenLimit": 1024,
                "supportedGenerationMethods": ["generateContent"]
            },
            {"name": 42, "displayName": "Invalid Model Identifier"},
            {
                "name": "models/fixture-kite-embedding-005",
                "baseModelId": "fixture-kite-embedding",
                "version": "005",
                "displayName": "Kite Embedding",
                "inputTokenLimit": 1536,
                "outputTokenLimit": 128,
                "supportedGenerationMethods": ["embedContent"]
            }
        ],
        "nextPageToken": "fixture-opaque+page/2=="
    }));
    let models = list_fixture(&server, response)
        .await
        .expect("parse fixture model listing");

    assert_eq!(
        models,
        [
            ModelInfo {
                id: "models/fixture-kite-sketch-001".into(),
                display_name: Some("Kite Sketch".into()),
                context_window: Some(4096),
                pricing: None,
            },
            ModelInfo {
                id: "models/fixture-kite-embedding-005".into(),
                display_name: Some("Kite Embedding".into()),
                context_window: Some(1536),
                pricing: None,
            },
        ]
    );
}

#[tokio::test]
async fn gemini_model_listing_reports_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "error": {
                "code": 429,
                "message": "Synthetic Gemini quota message",
                "status": "RESOURCE_EXHAUSTED"
            }
        }));
    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Protocol {code: -32010, message})
            if message == "model listing HTTP status 429"
    ));
}

#[tokio::test]
async fn gemini_model_listing_refuses_redirects_without_replaying_credentials() {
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
#[ignore = "requires NOKO_TEST_LIVE_GEMINI=1 and a dedicated Gemini test project API key"]
async fn live_gemini_model_listing() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GEMINI").as_deref() == Ok("1"),
        "live Gemini test requires NOKO_TEST_LIVE_GEMINI=1"
    );
    let key = std::env::var(TEST_KEY_ENV)
        .unwrap_or_else(|_| panic!("live Gemini test requires NOKO_TEST_GEMINI_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GEMINI_API_KEY must contain a nonempty API key"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = HttpxTransport::new();
    let models = tokio::time::timeout(
        Duration::from_secs(15),
        list_models(request(None, key), &transport, &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live Gemini model listing timed out"))
    .unwrap_or_else(|_| panic!("live Gemini model listing could not be verified"));
    assert!(
        !models.is_empty()
            && models.iter().all(|model| {
                model
                    .id
                    .strip_prefix("models/")
                    .is_some_and(|id| !id.trim().is_empty())
            })
            && models.iter().any(|model| {
                model
                    .display_name
                    .as_deref()
                    .is_some_and(|name| !name.trim().is_empty())
                    && model.context_window.is_some_and(|limit| limit > 0)
            }),
        "live Gemini returned an unexpected model listing shape"
    );
}
