use super::{ServiceState, ServiceStateError, execute, state_request};
use http::{Method, StatusCode, header};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header as match_header, method, path, query_param},
};

const PROJECT: &str = "900000000042";
const SERVICE: &str = "fixture-api.example.invalid";
const FIXTURE_PATH: &str = "/v1/projects/900000000042/services/fixture-api.example.invalid";
const TOKEN: &str = "fixture-service-usage-bearer";

async fn request_fixture(
    server: &MockServer,
    response: ResponseTemplate,
) -> Result<ServiceState, ServiceStateError> {
    Mock::given(method("GET"))
        .and(path(FIXTURE_PATH))
        .and(query_param("fields", "state"))
        .and(match_header(
            "authorization",
            "Bearer fixture-service-usage-bearer",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let mut request = state_request(PROJECT, SERVICE, TOKEN).expect("build fixture request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("serviceusage.googleapis.com"));
    assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
    assert!(request.body().is_empty());
    let target = request.uri().path_and_query().expect("request target");
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");

    let result = execute(request, &CancellationToken::new()).await;
    assert_eq!(
        server.received_requests().await.expect("request log").len(),
        1
    );
    result
}

#[tokio::test]
async fn reads_synthetic_service_state_over_loopback() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({"state": "DISABLED"}));

    let result = request_fixture(&server, response).await;
    assert_eq!(
        result.expect("read fixture service state"),
        ServiceState::Disabled
    );
}

#[tokio::test]
async fn returns_service_usage_rate_limit_with_no_retry() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({
            "error": {
                "code": 429,
                "status": "RESOURCE_EXHAUSTED",
                "message": "Synthetic Service Usage quota exceeded."
            }
        }));

    let result = request_fixture(&server, response).await;
    assert!(matches!(
        result,
        Err(ServiceStateError::Provider(StatusCode::TOO_MANY_REQUESTS))
    ));
}

#[tokio::test]
async fn refuses_service_usage_redirect_without_a_second_dispatch() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(307)
        .insert_header("location", format!("{}/unexpected-follow", server.uri()));

    let result = request_fixture(&server, response).await;
    assert!(matches!(
        result,
        Err(ServiceStateError::Provider(StatusCode::TEMPORARY_REDIRECT))
    ));
}
