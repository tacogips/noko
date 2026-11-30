use http::{HeaderValue, header::AUTHORIZATION};
use serde_json::{Value, json};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

use super::*;

const PROFILE: &str = "https://gmail.googleapis.com/gmail/v1/users/me/profile?fields=messagesTotal";
const PROFILE_PATH: &str = "/gmail/v1/users/me/profile";
const MOCK_TOKEN: &str = "fixture-gmail-token-not-valid";

fn bearer(token: &str) -> Option<HeaderMap> {
    let mut value = HeaderValue::from_str(&format!("Bearer {token}")).ok()?;
    value.set_sensitive(true);
    let mut headers = HeaderMap::new();
    headers.insert(AUTHORIZATION, value);
    Some(headers)
}

async fn read_from_mock(server: &MockServer) -> GmailResponse {
    let mut read = request(
        Method::GET,
        PROFILE,
        bearer(MOCK_TOKEN).expect("fixture bearer"),
        Bytes::new(),
    )
    .expect("admitted Gmail profile request");
    let target = read.uri().path_and_query().expect("profile request target");
    // Change only the admitted request's origin inside the localhost test.
    *read.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("loopback request target");
    GmailHttpClient::new(Duration::from_secs(5))
        .dispatch_get(read, 4096, &CancellationToken::new())
        .await
        .expect("profile response")
}

#[tokio::test]
async fn profile_read_sends_auth_and_metadata_selector_once() {
    let server = MockServer::start().await;
    let profile = json!({"messagesTotal":17});
    Mock::given(method("GET"))
        .and(path(PROFILE_PATH))
        .and(query_param("fields", "messagesTotal"))
        .and(header(
            "authorization",
            "Bearer fixture-gmail-token-not-valid",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(&profile))
        .expect(1)
        .mount(&server)
        .await;
    let response = read_from_mock(&server).await;
    assert_eq!(response.status, StatusCode::OK);
    assert_eq!(
        serde_json::from_slice::<Value>(&response.body).unwrap(),
        profile
    );
    let requests = server.received_requests().await.expect("capture request");
    assert_eq!(requests.len(), 1);
    assert!(requests[0].body.is_empty());
    assert_eq!(requests[0].url.query_pairs().count(), 1);
}

#[tokio::test]
async fn profile_read_returns_rejection_and_declines_redirect_without_retries() {
    for status in [429, 307] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(PROFILE_PATH))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/unexpected")
                    .insert_header("retry-after", "5"),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/unexpected"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let response = read_from_mock(&server).await;
        assert_eq!(response.status.as_u16(), status);
        assert_eq!(response.headers["retry-after"], "5");
    }
}

#[tokio::test]
#[ignore = "requires explicit live Gmail opt-in and a dedicated OAuth access token"]
async fn live_gmail_profile() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GMAIL").as_deref() == Ok("1"),
        "live Gmail test requires NOKO_TEST_LIVE_GMAIL=1"
    );
    let token = std::env::var("NOKO_TEST_GMAIL_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Gmail test requires NOKO_TEST_GMAIL_ACCESS_TOKEN"));
    assert!(
        !token.trim().is_empty(),
        "live Gmail test requires NOKO_TEST_GMAIL_ACCESS_TOKEN"
    );
    let headers = bearer(&token).unwrap_or_else(|| panic!("live Gmail token is invalid"));
    let client = GmailHttpClient::new(Duration::from_secs(10));
    let result = client
        .bounded_get(PROFILE, headers, 4096, &CancellationToken::new())
        .await;
    let Ok(response) = result else {
        panic!("live Gmail profile request failed");
    };
    assert!(
        response.status == StatusCode::OK,
        "live Gmail profile request returned an unexpected status"
    );
    let body = Zeroizing::new(response.body);
    assert!(
        serde_json::from_slice::<Value>(&body)
            .ok()
            .is_some_and(|metadata| metadata["messagesTotal"].is_u64()),
        "live Gmail profile response has an invalid shape"
    );
}
