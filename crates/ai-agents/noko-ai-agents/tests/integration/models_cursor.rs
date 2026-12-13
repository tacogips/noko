//! Wire contracts and explicitly enabled readiness for Cursor model discovery.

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

const TEST_KEY_ENV: &str = "NOKO_TEST_CURSOR_API_KEY";
const FIXTURE_KEY: &str = "fixture-cursor-model-list-key";

fn request(base_url: Option<String>, key: String) -> ListModelsRequest {
    ListModelsRequest {
        vendor: Vendor::CursorApi,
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
        .and(path("/v0/models"))
        .and(header(
            "authorization",
            "Basic Zml4dHVyZS1jdXJzb3ItbW9kZWwtbGlzdC1rZXk6",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let result = list_models(
        request(Some(format!("{}/v0", server.uri())), FIXTURE_KEY.into()),
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;

    let requests = server.received_requests().await.expect("fixture requests");
    let [wire_request] = requests.as_slice() else {
        panic!("expected exactly one Cursor model listing request");
    };
    assert!(wire_request.url.query().is_none());
    assert!(wire_request.body.is_empty());
    assert!(!wire_request.headers.contains_key("cookie"));
    result
}

#[tokio::test]
async fn cursor_model_listing_projects_native_string_ids_in_order() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "models": ["fixture-kite-build", 42, " ", null, "fixture-kite-check"]
    }));
    let models = list_fixture(&server, response)
        .await
        .expect("parse fixture model listing");

    assert_eq!(
        models,
        [
            ModelInfo {
                id: "fixture-kite-build".into(),
                display_name: None,
                context_window: None,
                pricing: None,
            },
            ModelInfo {
                id: "fixture-kite-check".into(),
                display_name: None,
                context_window: None,
                pricing: None,
            },
        ]
    );
}

#[tokio::test]
async fn cursor_model_listing_preserves_metadata_from_compatible_custom_endpoints() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({
        "data": [{
            "id": "fixture-kite-model",
            "display_name": "Fixture Kite Model",
            "context_window": 8192
        }]
    }));

    assert_eq!(
        list_fixture(&server, response).await.unwrap(),
        [ModelInfo {
            id: "fixture-kite-model".into(),
            display_name: Some("Fixture Kite Model".into()),
            context_window: Some(8192),
            pricing: None,
        }]
    );
}

#[tokio::test]
async fn cursor_model_listing_reports_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "error": "Synthetic Cursor model-list quota"
        }));
    assert!(matches!(
        list_fixture(&server, response).await,
        Err(AgentError::Protocol {code: -32010, message})
            if message == "model listing HTTP status 429"
    ));
}

#[tokio::test]
async fn cursor_model_listing_refuses_redirects_without_replaying_credentials() {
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
#[ignore = "requires NOKO_TEST_LIVE_CURSOR=1 and a dedicated Cursor Cloud Agents test API key"]
async fn live_cursor_model_listing() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_CURSOR").as_deref() == Ok("1"),
        "live Cursor test requires NOKO_TEST_LIVE_CURSOR=1"
    );
    let key = std::env::var(TEST_KEY_ENV)
        .unwrap_or_else(|_| panic!("live Cursor test requires NOKO_TEST_CURSOR_API_KEY"));
    assert!(
        !key.is_empty()
            && key
                .bytes()
                .all(|byte| byte.is_ascii_graphic() && byte != b':'),
        "NOKO_TEST_CURSOR_API_KEY must contain a nonempty API key"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = HttpxTransport::new();
    let models = tokio::time::timeout(
        Duration::from_secs(15),
        list_models(request(None, key), &transport, &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live Cursor model listing timed out"))
    .unwrap_or_else(|_| panic!("live Cursor model listing could not be verified"));
    assert!(
        !models.is_empty()
            && models
                .iter()
                .all(|model| !model.id.trim().is_empty() && model.id != "default"),
        "live Cursor returned an unexpected model listing shape"
    );
}
