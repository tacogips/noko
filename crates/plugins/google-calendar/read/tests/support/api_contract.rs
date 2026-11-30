use std::time::Duration;

use serde_json::json;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

use super::{Bytes, CalendarReader, CancellationToken, Method, ReadError, Url, Value, endpoint};

const MOCK_TOKEN: &str = "fixture-gcal-token-not-valid";
const LIST_PATH: &str = "/calendar/v3/users/me/calendarList";

fn limited_calendar_list() -> Result<Url, ReadError> {
    let mut url = endpoint(&["users", "me", "calendarList"])?;
    url.query_pairs_mut()
        .append_pair("maxResults", "1")
        .append_pair("fields", "kind");
    Ok(url)
}

async fn read_from_mock(server: &MockServer) -> Result<Value, ReadError> {
    let url = limited_calendar_list()?;
    assert_eq!(url.scheme(), "https");
    assert_eq!(url.host_str(), Some("www.googleapis.com"));
    assert_eq!(url.path(), LIST_PATH);

    // Keep the planned path and query while selecting the test origin.
    let mut local = Url::parse(&server.uri()).expect("loopback origin");
    local.set_path(url.path());
    local.set_query(url.query());
    CalendarReader::default()
        .request(
            Method::GET,
            local,
            MOCK_TOKEN,
            Bytes::new(),
            &CancellationToken::new(),
        )
        .await
}

#[tokio::test]
async fn calendar_list_sends_bearer_and_query_to_loopback() {
    let server = MockServer::start().await;
    let collection = json!({"kind":"calendar#calendarList"});
    Mock::given(method("GET"))
        .and(path(LIST_PATH))
        .and(query_param("maxResults", "1"))
        .and(query_param("fields", "kind"))
        .and(header(
            "authorization",
            "Bearer fixture-gcal-token-not-valid",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(&collection))
        .expect(1)
        .mount(&server)
        .await;

    assert_eq!(read_from_mock(&server).await.unwrap(), collection);
    let requests = server.received_requests().await.expect("capture request");
    assert_eq!(requests.len(), 1);
    assert!(requests[0].body.is_empty());
    assert_eq!(requests[0].url.query_pairs().count(), 2);
}

#[tokio::test]
async fn read_failure_is_reported_and_redirect_is_never_followed() {
    for status in [403, 307] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(LIST_PATH))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/other")
                    .set_body_json(json!({"error":{"message":"Invented response"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/other"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        assert!(
            matches!(read_from_mock(&server).await, Err(ReadError::Status(code)) if code == status)
        );
    }
}

#[tokio::test]
#[ignore = "requires explicit live Calendar opt-in and a dedicated OAuth access token"]
async fn live_gcal_calendar_list() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GCAL").as_deref() == Ok("1"),
        "live Calendar test requires NOKO_TEST_LIVE_GCAL=1"
    );
    let token = std::env::var("NOKO_TEST_GCAL_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Calendar test requires NOKO_TEST_GCAL_ACCESS_TOKEN"));
    assert!(
        !token.trim().is_empty(),
        "live Calendar test requires NOKO_TEST_GCAL_ACCESS_TOKEN"
    );

    let url =
        limited_calendar_list().unwrap_or_else(|_| panic!("live Calendar request is invalid"));
    let reader = CalendarReader::default();
    let cancel = CancellationToken::new();
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        reader.request(Method::GET, url, &token, Bytes::new(), &cancel),
    )
    .await;
    let Ok(Ok(response)) = result else {
        panic!("live Calendar list request failed");
    };
    assert!(
        response.get("kind").and_then(Value::as_str) == Some("calendar#calendarList"),
        "live Calendar list response has an invalid shape"
    );
}
