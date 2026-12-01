#![cfg(unix)]

use noko_google_auth::{
    SecretString,
    storage::{GoogleOAuthTokenCodec, StoredTokenCodec},
};
use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, TokenRequest, TokenResponse};
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, header, method, path},
};

// The only rewritten destination is a literal loopback address supplied by wiremock.
struct LoopbackTransport {
    url: String,
    inner: HttpxOAuthTransport,
}
impl LoopbackTransport {
    fn new(url: String) -> Self {
        let parsed = url::Url::parse(&url).unwrap();
        assert_eq!(parsed.scheme(), "http");
        assert_eq!(parsed.host_str(), Some("127.0.0.1"));
        Self {
            url,
            inner: HttpxOAuthTransport::new(),
        }
    }
}
impl HttpTransport for LoopbackTransport {
    fn post_form<'a>(
        &'a self,
        mut request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        assert_eq!(request.url, "https://oauth2.googleapis.com/token");
        request.url.clone_from(&self.url);
        self.inner.post_form(request, cancel)
    }
}
fn codec(server: &MockServer) -> GoogleOAuthTokenCodec {
    GoogleOAuthTokenCodec::new(
        "id +/&".into(),
        Some(SecretString::new("secret +/&")),
        Arc::new(LoopbackTransport::new(format!("{}/token", server.uri()))),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
}
const STORED: &[u8] = br#"{"access_token":"expired","expires_at":1,"refresh_token":"refresh +/&"}"#;

#[tokio::test]
async fn expired_stored_credential_refreshes_with_encoded_form_and_rotates() {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/token"))
        .and(header("content-type", "application/x-www-form-urlencoded"))
        .and(header("accept", "application/json"))
        .and(body_string("client_id=id%20%2B%2F%26&client_secret=secret%20%2B%2F%26&grant_type=refresh_token&refresh_token=refresh%20%2B%2F%26"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(r#"{"access_token":"new-token","refresh_token":"rotated","expires_in":3600}"#, "application/json"))
        .expect(1).mount(&server).await;
    let result = codec(&server)
        .refresh(STORED.to_vec(), CancellationToken::new())
        .await
        .unwrap();
    let value: serde_json::Value = serde_json::from_slice(&result).unwrap();
    assert_eq!(value["access_token"], "new-token");
    assert_eq!(value["refresh_token"], "rotated");
    assert!(value["expires_at"].as_u64().unwrap() > 1);
}

#[tokio::test]
async fn invalid_oversized_and_redirect_responses_are_rejected_without_secrets() {
    for response in [
        ResponseTemplate::new(400).set_body_raw(
            r#"{"error":"invalid_grant","error_description":"refresh +/& secret +/&"}"#,
            "application/json",
        ),
        ResponseTemplate::new(200).set_body_raw(
            r#"{"access_token":"token","expires_in":0}"#,
            "application/json",
        ),
        ResponseTemplate::new(200).set_body_raw("x".repeat(1_048_577), "text/plain"),
        ResponseTemplate::new(302).insert_header("Location", "/target"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/token"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let error = codec(&server)
            .refresh(STORED.to_vec(), CancellationToken::new())
            .await
            .unwrap_err();
        let rendered = format!("{error:?} {error}");
        assert!(!rendered.contains("refresh +/&"));
        assert!(!rendered.contains("secret +/&"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
