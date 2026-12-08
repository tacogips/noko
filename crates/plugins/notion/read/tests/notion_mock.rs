use http::{Request, StatusCode};
use noko_httpx::Outcome;
use noko_plugin_notion_core::{
    NOTION_VERSION, classify_notion_failure, retry_after_seconds,
    transport::{Transport, notion_request},
};
use noko_plugin_notion_read::build_request;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const TOKEN: &str = "fixture-notion-token-not-valid";
const BLOCK: &str = "00000000-0000-4000-8000-000000000741";
const CURSOR: &str = "fixture+cursor/=";

fn request_to_mock(server: &MockServer) -> Request<bytes::Bytes> {
    let args = json!({"id":BLOCK,"pageSize":2,"startCursor":CURSOR});
    let plan = build_request(
        "blockChildren",
        args.as_object().expect("fixture arguments"),
    )
    .expect("plan block children read");
    let mut request = notion_request(plan.method, &plan.path, plan.body.as_ref(), TOKEN)
        .expect("authenticated read request");
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("api.notion.com"));
    let relative = request
        .uri()
        .path_and_query()
        .expect("Notion request target");

    // Keep the production path, query and headers while selecting the test origin.
    *request.uri_mut() = format!("{}{relative}", server.uri())
        .parse()
        .expect("loopback request target");
    request
}

#[tokio::test]
async fn read_plan_sends_auth_version_and_pagination_to_loopback() {
    let server = MockServer::start().await;
    let page = json!({
        "object":"list",
        "results":[{"object":"block","id":"00000000-0000-4000-8000-000000000742","type":"paragraph","paragraph":{"rich_text":[]}}],
        "next_cursor":"fixture-next-cursor",
        "has_more":true,
    });
    Mock::given(method("GET"))
        .and(path(format!("/v1/blocks/{BLOCK}/children")))
        .and(query_param("page_size", "2"))
        .and(query_param("start_cursor", CURSOR))
        .and(header(
            "authorization",
            "Bearer fixture-notion-token-not-valid",
        ))
        .and(header("notion-version", NOTION_VERSION))
        .respond_with(ResponseTemplate::new(200).set_body_json(&page))
        .expect(1)
        .mount(&server)
        .await;

    let response = Transport::loopback_fixture()
        .execute(request_to_mock(&server), &CancellationToken::new(), 4096)
        .await
        .expect("Notion list response");
    assert_eq!(response.status, StatusCode::OK);
    assert_eq!(
        serde_json::from_slice::<Value>(&response.body).unwrap(),
        page
    );
    let requests = server.received_requests().await.expect("capture requests");
    assert_eq!(requests.len(), 1);
    assert!(requests[0].body.is_empty());
}

#[tokio::test]
async fn rate_limited_read_preserves_retry_hint_without_retrying() {
    let server = MockServer::start().await;
    let error = json!({"object":"error","code":"rate_limited","message":"Invented rate limit","status":429});
    Mock::given(method("GET"))
        .and(path(format!("/v1/blocks/{BLOCK}/children")))
        .respond_with(
            ResponseTemplate::new(429)
                .insert_header("retry-after", "7")
                .set_body_json(&error),
        )
        .expect(1)
        .mount(&server)
        .await;
    let response = Transport::loopback_fixture()
        .execute(request_to_mock(&server), &CancellationToken::new(), 4096)
        .await
        .expect("Notion failure response");
    assert_eq!(response.status, StatusCode::TOO_MANY_REQUESTS);
    let body: Value = serde_json::from_slice(&response.body).unwrap();
    assert_eq!(body, error);
    let disposition = classify_notion_failure(
        Some(Outcome::Rejected),
        Some(response.status.as_u16()),
        body["code"].as_str(),
    );
    assert!(disposition.retryable);
    assert_eq!(
        retry_after_seconds(response.headers["retry-after"].to_str().unwrap()),
        Some(7)
    );
}
