use http::{HeaderValue, header::AUTHORIZATION};
use serde_json::{Value, json};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

use super::*;

const PROFILE: &str = crate::profile::PROFILE_URL;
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
        .dispatch_get(
            read,
            crate::profile::PROFILE_RESPONSE_LIMIT,
            &CancellationToken::new(),
        )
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

struct LoopbackMessageTransport<'a>(&'a MockServer);
impl crate::message::MessageTransport for LoopbackMessageTransport<'_> {
    fn get<'a>(
        &'a self,
        url: &'a str,
        headers: HeaderMap,
        cancel: &'a CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>,
    > {
        Box::pin(async move {
            let mut outgoing = request(Method::GET, url, headers, Bytes::new())?;
            let target = outgoing.uri().path_and_query().unwrap().to_string();
            *outgoing.uri_mut() = format!("{}{target}", self.0.uri()).parse().unwrap();
            GmailHttpClient::new(Duration::from_secs(5))
                .dispatch_get(outgoing, crate::message::MESSAGE_RESPONSE_LIMIT, cancel)
                .await
        })
    }
}

#[tokio::test]
async fn message_reader_runs_through_authenticated_bounded_loopback() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/gmail/v1/users/me/messages/fixture-1"))
        .and(query_param("format", "metadata"))
        .and(query_param("fields", "id,threadId,snippet"))
        .and(header(
            "authorization",
            "Bearer fixture-gmail-token-not-valid",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "id": "fixture-1", "threadId": "thread-1", "snippet": "synthetic",
            "payload": {"body": "must not escape projection"}
        })))
        .expect(1)
        .mount(&server)
        .await;
    let args = ["message", "get", "--id", "fixture-1"].map(str::to_owned);
    let output = crate::message::run_reader(
        &args,
        MOCK_TOKEN,
        &LoopbackMessageTransport(&server),
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(
        output,
        json!({"ok":true,"data":{"id":"fixture-1", "threadId":"thread-1", "snippet":"synthetic"}})
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].url.query_pairs().count(), 2);
    assert!(requests[0].body.is_empty());
}

#[tokio::test]
async fn message_reader_rejects_auth_and_oversized_responses() {
    for (status, body) in [(401, "{}".to_owned()), (200, "x".repeat(65537))] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(status).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let args = ["message", "get", "--id", "fixture-1"].map(str::to_owned);
        let result = crate::message::run_reader(
            &args,
            MOCK_TOKEN,
            &LoopbackMessageTransport(&server),
            &CancellationToken::new(),
        )
        .await;
        if status == 401 {
            assert!(matches!(
                result,
                Err(crate::message::MessageError::AuthRequired)
            ));
        } else {
            assert!(matches!(
                result,
                Err(crate::message::MessageError::Transport(_))
            ));
        }
    }
}

#[tokio::test]
async fn production_client_bounded_get_enforces_limit() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(PROFILE_PATH))
        .and(header(
            "authorization",
            "Bearer fixture-gmail-token-not-valid",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_string("12345"))
        .expect(1)
        .mount(&server)
        .await;
    let client = GmailHttpClient::with_loopback(Duration::from_secs(5), &server.uri());
    let result = client
        .bounded_get(
            PROFILE,
            bearer(MOCK_TOKEN).unwrap(),
            4,
            &CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(GmailHttpError::Http(_))));
}

#[tokio::test]
async fn production_mutation_sends_once_and_rejects_redirect_or_oversized_response() {
    for (status, body, expected) in [
        (200, "ok", None),
        (
            307,
            "secret-provider-detail",
            Some(crate::transport::MutationTransportResult::ProviderApiError),
        ),
        (
            200,
            "oversized",
            Some(crate::transport::MutationTransportResult::OutcomeUnknown),
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/gmail/v1/users/me/messages/fixture-1/modify"))
            .and(header(
                "authorization",
                "Bearer fixture-gmail-token-not-valid",
            ))
            .and(header("content-type", "application/json"))
            .and(wiremock::matchers::body_json(
                json!({"addLabelIds": ["STARRED"]}),
            ))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/unexpected")
                    .set_body_string(body),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/unexpected"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let request = Request::post(
            "https://gmail.googleapis.com/gmail/v1/users/me/messages/fixture-1/modify",
        )
        .header(AUTHORIZATION, "Bearer fixture-gmail-token-not-valid")
        .header("content-type", "application/json")
        .body(Bytes::from_static(br#"{"addLabelIds":["STARRED"]}"#))
        .unwrap();
        let client = GmailHttpClient::with_loopback(Duration::from_secs(5), &server.uri());
        let result = client
            .mutation_once(request, 4, &CancellationToken::new(), 0, 3)
            .await;
        if let Some(expected) = expected {
            let error = result.unwrap_err();
            assert!(matches!(&error, GmailHttpError::Mutation(actual) if *actual == expected));
            assert!(!format!("{error:?} {error}").contains("secret-provider-detail"));
        } else {
            assert_eq!(result.unwrap().body, b"ok");
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn production_mutation_returns_provider_failure_once_for_caller_classification() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/gmail/v1/users/me/messages/fixture-1/modify"))
        .and(header(
            "authorization",
            "Bearer fixture-gmail-token-not-valid",
        ))
        .and(wiremock::matchers::body_json(
            json!({"addLabelIds": ["STARRED"]}),
        ))
        .respond_with(ResponseTemplate::new(500).set_body_string("fixture-provider-error"))
        .expect(1)
        .mount(&server)
        .await;
    let request =
        Request::post("https://gmail.googleapis.com/gmail/v1/users/me/messages/fixture-1/modify")
            .header(AUTHORIZATION, "Bearer fixture-gmail-token-not-valid")
            .body(Bytes::from_static(br#"{"addLabelIds":["STARRED"]}"#))
            .unwrap();
    let client = GmailHttpClient::with_loopback(Duration::from_secs(5), &server.uri());
    let response = client
        .mutation_once(request, 128, &CancellationToken::new(), 0, 3)
        .await
        .unwrap();
    assert_eq!(response.status, StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(response.body, b"fixture-provider-error");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
