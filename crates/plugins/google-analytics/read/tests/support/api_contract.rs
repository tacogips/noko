use serde_json::json;
use url::Url;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

use super::*;

const TOKEN: &str = "fixture-ga-token-not-valid";
const SUMMARIES: &str = "https://analyticsadmin.googleapis.com/v1beta/accountSummaries";
const SUMMARIES_PATH: &str = "/v1beta/accountSummaries";
const LIMIT: u64 = 4096;

fn summaries_request(
    token: &SecretValue,
    fields: &str,
    cursor: Option<&str>,
) -> Result<Request<Bytes>, &'static str> {
    let mut url = Url::parse(SUMMARIES).map_err(|_| "invalid account summaries URL")?;
    url.query_pairs_mut()
        .append_pair("pageSize", "1")
        .append_pair("fields", fields);
    if let Some(cursor) = cursor {
        url.query_pairs_mut().append_pair("pageToken", cursor);
    }
    authenticated_get(url.as_str(), token)
}

fn to_mock(mut request: Request<Bytes>, server: &MockServer) -> Request<Bytes> {
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("analyticsadmin.googleapis.com"));
    let target = request.uri().path_and_query().expect("Analytics target");
    // Keep the production request target and headers. Change only the test origin.
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("loopback request target");
    request
}

fn one_attempt() -> HttpxClient {
    HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        timeout: Some(Duration::from_secs(10)),
        ..ClientOptions::default()
    })
}

#[tokio::test]
async fn production_account_lookup_sends_auth_and_handles_provider_failure() {
    let profile =
        json!({"name":"accounts/947405000001","displayName":"Invented Analytics Account"});
    let token = SecretValue::new(TOKEN.into());
    for status in [200, 403] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v1beta/accounts/947405000001"))
            .and(header("authorization", "Bearer fixture-ga-token-not-valid"))
            .respond_with(
                ResponseTemplate::new(status).set_body_json(if status == 200 {
                    profile.clone()
                } else {
                    json!({"error":{"code":403,"message":"Invented permission denial"}})
                }),
            )
            .expect(1)
            .mount(&server)
            .await;
        let request = to_mock(
            account_request("accounts/947405000001", &token).unwrap(),
            &server,
        );
        let response = dispatch_account_read(
            &account_transport(),
            request,
            &CancellationToken::new(),
            LIMIT,
        )
        .await;
        if status == 200 {
            assert_eq!(response.unwrap(), profile);
        } else {
            assert_eq!(response.unwrap_err(), "account request was rejected");
        }
        let requests = server.received_requests().await.expect("capture request");
        assert_eq!(requests.len(), 1);
        assert!(requests[0].body.is_empty());
    }
}

#[tokio::test]
async fn account_summaries_reads_one_mock_page_with_opaque_pagination() {
    let server = MockServer::start().await;
    let fields = "accountSummaries/propertySummaries/property,nextPageToken";
    let cursor = "fixture+cursor/=";
    let page = json!({
        "accountSummaries":[{"propertySummaries":[{"property":"properties/947405000009"}]}],
        "nextPageToken":"fixture-next-page",
    });
    Mock::given(method("GET"))
        .and(path(SUMMARIES_PATH))
        .and(query_param("pageSize", "1"))
        .and(query_param("pageToken", cursor))
        .and(query_param("fields", fields))
        .and(header("authorization", "Bearer fixture-ga-token-not-valid"))
        .respond_with(ResponseTemplate::new(200).set_body_json(&page))
        .expect(1)
        .mount(&server)
        .await;
    let token = SecretValue::new(TOKEN.into());
    let request = to_mock(
        summaries_request(&token, fields, Some(cursor)).unwrap(),
        &server,
    );
    let response = dispatch_account_read(&one_attempt(), request, &CancellationToken::new(), LIMIT)
        .await
        .unwrap();
    assert_eq!(response, page);
    let requests = server.received_requests().await.expect("capture request");
    assert_eq!(requests.len(), 1);
    assert!(requests[0].body.is_empty());
    assert_eq!(requests[0].url.query_pairs().count(), 3);
}

#[tokio::test]
#[ignore = "requires explicit live Analytics opt-in and a dedicated read-only access token"]
async fn live_ga_account_summaries() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GA").as_deref() == Ok("1"),
        "live Analytics test requires NOKO_TEST_LIVE_GA=1"
    );
    let token = std::env::var("NOKO_TEST_GA_ACCESS_TOKEN")
        .map(SecretValue::new)
        .unwrap_or_else(|_| panic!("live Analytics test requires NOKO_TEST_GA_ACCESS_TOKEN"));
    assert!(
        !token.expose().trim().is_empty(),
        "live Analytics test requires NOKO_TEST_GA_ACCESS_TOKEN"
    );
    let request = summaries_request(&token, "nextPageToken", None)
        .unwrap_or_else(|_| panic!("live Analytics summaries request is invalid"));
    let client = one_attempt();
    let cancel = CancellationToken::new();
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        dispatch_account_read(&client, request, &cancel, LIMIT),
    )
    .await;
    let Ok(Ok(response)) = result else {
        panic!("live Analytics summaries request failed");
    };
    assert!(
        response.as_object().is_some_and(|page| {
            page.iter().all(|(key, value)| {
                key == "nextPageToken" && value.as_str().is_some_and(|token| token.len() <= 2048)
            })
        }),
        "live Analytics summaries response has an invalid shape"
    );
}
