use std::collections::BTreeMap;

use bytes::Bytes;
use http::{Method, Request};
use noko_plugin_instagram_core::transport::{LoginMode, execute_once, graph_request};
use noko_plugin_instagram_read::{ReadRequest, ReadResponse, ReaderService, operations};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const TOKEN: &str = "fixture-ig-token-not-valid";
const AUTHORIZATION: &str = "Bearer fixture-ig-token-not-valid";

fn request_to_mock(server: &MockServer, planned: &ReadRequest) -> Request<Bytes> {
    let mut request = graph_request(
        LoginMode::Instagram,
        Method::GET,
        &planned.path,
        TOKEN,
        Bytes::new(),
    )
    .expect("Graph request plan");
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("graph.instagram.com"));
    let relative = request
        .uri()
        .path_and_query()
        .expect("Graph request target");

    // Only the test origin changes. Preserve the produced method, target and headers.
    *request.uri_mut() = format!("{}{relative}", server.uri())
        .parse()
        .expect("loopback request target");
    request
}

async fn read_from_mock(
    server: &MockServer,
    planned: &ReadRequest,
) -> Result<ReadResponse, &'static str> {
    let body = execute_once(request_to_mock(server, planned), &CancellationToken::new()).await?;
    ReaderService::decode(&body)
}

#[tokio::test]
async fn media_list_sends_planned_fields_cursor_and_bearer_to_loopback() {
    let server = MockServer::start().await;
    let posts = json!([{"id":"fixture-media-001","caption":"Invented test image"}]);
    let paging = json!({"cursors":{"after":"fixture_next_=-"}});
    Mock::given(method("GET"))
        .and(path("/v26.0/fixture-ig-account-001/media"))
        .and(query_param(
            "fields",
            "id,caption,media_type,media_product_type,media_url,permalink,timestamp,username",
        ))
        .and(query_param("limit", "2"))
        .and(query_param("after", "fixture_A=-"))
        .and(header("authorization", AUTHORIZATION))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":posts,"paging":paging,
        })))
        .expect(1)
        .mount(&server)
        .await;

    let planned = operations::plan_operation(
        &["media".into(), "list".into()],
        &BTreeMap::from([
            ("account-id".into(), "fixture-ig-account-001".into()),
            ("limit".into(), "2".into()),
            ("after".into(), "fixture_A=-".into()),
        ]),
        None,
    )
    .expect("media list request");
    let response = read_from_mock(&server, &planned).await.expect("read page");
    assert_eq!(response.data, posts);
    assert_eq!(response.paging, Some(paging));

    let requests = server.received_requests().await.expect("captured requests");
    assert_eq!(requests.len(), 1);
    assert!(
        requests[0]
            .url
            .query_pairs()
            .all(|(key, _)| key != "access_token")
    );
}

#[tokio::test]
async fn rejects_provider_and_http_failures_without_a_second_request() {
    let mock_error = json!({"error":{"code":42,"message":"Invented provider error"}});
    for (status, outcome) in [(200, "PROVIDER_FAILED"), (429, "TRANSPORT_FAILED")] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v26.0/me"))
            .and(query_param("fields", "id"))
            .and(header("authorization", AUTHORIZATION))
            .respond_with(ResponseTemplate::new(status).set_body_json(&mock_error))
            .expect(1)
            .mount(&server)
            .await;
        let planned = ReadRequest {
            path: "me?fields=id".into(),
        };
        assert_eq!(read_from_mock(&server, &planned).await, Err(outcome));
    }
}
