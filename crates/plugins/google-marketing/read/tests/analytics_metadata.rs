//! REST contract tests using synthetic Google Analytics metadata over loopback.

use http::{Method, StatusCode, header};
use noko_plugin_gmarketing_core::http::{Response, execute, single_shot_client};
use noko_plugin_gmarketing_read::requests::{ReadOperation, build_request};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header as match_header, method, path},
};

const FIXTURE_PROPERTY: &str = "900000010";
const FIXTURE_PATH: &str = "/v1beta/properties/900000010/metadata";
const FIXTURE_TOKEN: &str = "fixture-analytics-bearer";

async fn read_fixture(server: &MockServer, response: ResponseTemplate) -> Response {
    Mock::given(method("GET"))
        .and(path(FIXTURE_PATH))
        .and(match_header(
            "authorization",
            "Bearer fixture-analytics-bearer",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let mut request = build_request(
        ReadOperation::AnalyticsMetadata {
            property: FIXTURE_PROPERTY,
        },
        FIXTURE_TOKEN,
        None,
    )
    .expect("build Analytics Metadata request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(
        request.uri().to_string(),
        format!("https://analyticsdata.googleapis.com{FIXTURE_PATH}")
    );
    assert!(!request.headers().contains_key("developer-token"));
    assert!(!request.headers().contains_key(header::COOKIE));
    assert!(request.body().is_empty());

    let path = request.uri().path_and_query().expect("read target");
    *request.uri_mut() = format!("{}{path}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");
    let response = execute(
        &single_shot_client(),
        request,
        &CancellationToken::new(),
        16 * 1024,
    )
    .await
    .expect("dispatch Analytics Metadata request");

    let requests = server.received_requests().await.expect("recorded requests");
    assert_eq!(requests.len(), 1);
    response
}

#[tokio::test]
async fn analytics_metadata_returns_synthetic_dimensions_and_metrics() {
    let server = MockServer::start().await;
    let metadata = json!({
        "name": "properties/900000010/metadata",
        "dimensions": [{
            "apiName": "customEvent:kitePaperColor",
            "uiName": "Kite paper color",
            "description": "Color chosen for an invented workshop kite.",
            "customDefinition": true
        }],
        "metrics": [{
            "apiName": "customEvent:kitesFolded",
            "uiName": "Kites folded",
            "description": "Kites folded during a synthetic workshop.",
            "type": "TYPE_INTEGER",
            "customDefinition": true
        }]
    });

    let response = read_fixture(&server, ResponseTemplate::new(200).set_body_json(&metadata)).await;
    assert_eq!(response.status, StatusCode::OK);
    let body: Value = serde_json::from_slice(&response.body).expect("parse fixture metadata");
    assert_eq!(body, metadata);
}

#[tokio::test]
async fn analytics_metadata_yields_rate_limit_without_retry() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "error": {
                "code": 429,
                "status": "RESOURCE_EXHAUSTED",
                "message": "Synthetic metadata quota exhausted."
            }
        }));

    let response = read_fixture(&server, response).await;
    assert_eq!(response.status, StatusCode::TOO_MANY_REQUESTS);
}
