use std::time::Duration;

use serde_json::json;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
    sync::oneshot,
    time::timeout,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

use super::{Bytes, CalendarReader, CancellationToken, Method, ReadError, Url, Value, endpoint};

const MOCK_TOKEN: &str = "fixture-gcal-token-not-valid";
const LIST_PATH: &str = "/calendar/v3/users/me/calendarList";

fn limited_calendar_list() -> Result<Url, ReadError> {
    let mut url = endpoint(
        &Url::parse(super::BASE).unwrap(),
        &["users", "me", "calendarList"],
    )?;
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
async fn incomplete_response_is_cancellable_and_disconnect_is_redacted() {
    for cancel_body in [true, false] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!(
            "http://{}{LIST_PATH}",
            listener.local_addr().unwrap()
        ))
        .unwrap();
        let (prefix_sent, prefix_received) = oneshot::channel();
        let (release, hold) = oneshot::channel();
        let peer = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(stream);
            let mut headers = Vec::new();
            loop {
                let start = headers.len();
                assert_ne!(stream.read_until(b'\n', &mut headers).await.unwrap(), 0);
                if &headers[start..] == b"\r\n" {
                    break;
                }
            }
            assert!(headers.starts_with(format!("GET {LIST_PATH} HTTP/1.1\r\n").as_bytes()));
            stream
                .get_mut()
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{\"fixture\":")
                .await
                .unwrap();
            prefix_sent.send(()).unwrap();
            hold.await.unwrap();
        });
        let reader = CalendarReader::default();
        let cancel = CancellationToken::new();
        let request = reader.request(Method::GET, url, MOCK_TOKEN, Bytes::new(), &cancel);
        tokio::pin!(request);
        timeout(Duration::from_secs(3), async {
            tokio::select! {
                result = &mut request => panic!("request ended before the partial response: {result:?}"),
                sent = prefix_received => sent.unwrap(),
            }
        })
        .await
        .unwrap();
        assert!(
            timeout(Duration::from_millis(50), &mut request)
                .await
                .is_err()
        );

        if cancel_body {
            cancel.cancel();
            let result = timeout(Duration::from_secs(3), &mut request).await.unwrap();
            assert!(matches!(result, Err(ReadError::Transport)));
            release.send(()).unwrap();
        } else {
            release.send(()).unwrap();
            let result = timeout(Duration::from_secs(3), &mut request).await.unwrap();
            assert_eq!(result.unwrap_err().to_string(), "invalid calendar response");
        }
        peer.await.unwrap();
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

#[tokio::test]
async fn configured_reader_calls_loopback() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(LIST_PATH))
        .and(header(
            "authorization",
            "Bearer fixture-gcal-token-not-valid",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"items": []})))
        .expect(1)
        .mount(&server)
        .await;
    let reader =
        CalendarReader::with_loopback_base_url(&format!("{}/calendar/v3/", server.uri())).unwrap();
    assert_eq!(
        reader
            .calendar_list(MOCK_TOKEN, &CancellationToken::new())
            .await
            .unwrap(),
        json!({"items": []})
    );
}

#[test]
fn configured_reader_rejects_unsafe_urls() {
    for url in [
        "http://example.com/",
        "http://localhost/",
        "http://localhost.evil.example/",
        "http://127.0.0.1@evil.example/",
        "https://example.com\\@evil.example/",
        "https://user@example.com/",
        "https://example.com/?q=1",
        "ftp://localhost/",
    ] {
        assert!(CalendarReader::with_loopback_base_url(url).is_err());
    }
    assert!(CalendarReader::with_loopback_base_url("http://[::1]:1234/calendar/v3/").is_ok());
    assert!(CalendarReader::with_base_url("https://example.com/calendar/v3/").is_err());
}

#[tokio::test]
async fn provider_credentials_are_scrubbed_from_json_and_failure_is_typed() {
    for (token, body, succeeds) in [
        (
            MOCK_TOKEN,
            format!(r#"{{"id":"{MOCK_TOKEN}{MOCK_TOKEN}"}}"#),
            true,
        ),
        ("null", "null".to_owned(), false),
        ("0", "0".to_owned(), false),
        ("1", "1".to_owned(), false),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_string(body))
            .mount(&server)
            .await;
        let reader =
            CalendarReader::with_loopback_base_url(&format!("{}/calendar/v3/", server.uri()))
                .unwrap();
        let result = reader.calendar_list(token, &CancellationToken::new()).await;
        if succeeds {
            let text = result.unwrap().to_string();
            assert!(!text.contains(token));
            assert!(text.contains("[REDACTED]"));
        } else {
            assert!(matches!(result, Err(ReadError::Redaction(_))));
        }
    }
}
