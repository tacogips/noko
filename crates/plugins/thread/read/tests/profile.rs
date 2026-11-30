//! Loopback coverage for the Threads profile read using synthetic fixtures.

use std::collections::BTreeMap;

use http::{Method, StatusCode, header};
use noko_plugin_thread_core::transport::{Error, Transport};
use noko_plugin_thread_read::request_for;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

const FIXTURE_TOKEN: &str = "fixture-threads+scope/=";

async fn read_profile(server: &MockServer, response: ResponseTemplate) -> Result<Vec<u8>, Error> {
    Mock::given(method("GET"))
        .and(path("/v1.0/me"))
        .and(query_param("fields", "id,username"))
        .and(query_param("access_token", FIXTURE_TOKEN))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let options = BTreeMap::from([("fields".into(), "id,username".into())]);
    let mut request = request_for("me", &options, FIXTURE_TOKEN).expect("build fixture request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("graph.threads.com"));
    assert!(!request.headers().contains_key(header::COOKIE));
    assert!(request.body().is_empty());
    let path = request
        .uri()
        .path_and_query()
        .expect("Threads request target");
    *request.uri_mut() = format!("{}{path}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");

    let result = Transport::default()
        .execute(request, &CancellationToken::new())
        .await;
    assert_eq!(
        server.received_requests().await.expect("request log").len(),
        1
    );
    result
}

#[tokio::test]
async fn profile_read_returns_synthetic_identity() {
    let server = MockServer::start().await;
    let profile = json!({"id": "9999000000000042", "username": "fixture_kite_lab"});
    let body = read_profile(&server, ResponseTemplate::new(200).set_body_json(&profile))
        .await
        .expect("read fixture profile");
    let parsed: Value = serde_json::from_slice(&body).expect("parse fixture profile");
    assert_eq!(parsed, profile);
}

#[tokio::test]
async fn profile_rate_limit_keeps_status_without_retrying() {
    let server = MockServer::start().await;
    let result = read_profile(
        &server,
        ResponseTemplate::new(429)
            .insert_header("retry-after", "0")
            .set_body_json(json!({
                "error": {
                    "type": "OAuthException",
                    "message": "Synthetic Threads quota reached.",
                    "code": 4
                }
            })),
    )
    .await;
    assert!(matches!(
        result,
        Err(Error::Response(StatusCode::TOO_MANY_REQUESTS))
    ));
}
