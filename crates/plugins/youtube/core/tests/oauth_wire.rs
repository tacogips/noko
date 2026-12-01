use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, TokenRequest, TokenResponse};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, header, method, path},
};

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
#[tokio::test]
async fn refresh_sends_encoded_credentials_and_returns_provider_response() {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/token"))
        .and(header("content-type", "application/x-www-form-urlencoded"))
        .and(header("accept", "application/json"))
        .and(body_string("client_id=id%20%2B%2F%26&client_secret=secret%20%2B%2F%26&grant_type=refresh_token&refresh_token=refresh%20%2B%2F%26"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(r#"{"access_token":"synthetic","expires_in":3600}"#, "application/json"))
        .expect(1).mount(&server).await;
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let response = noko_plugin_youtube_core::oauth::refresh(
        &transport,
        "id +/&",
        "secret +/&",
        "refresh +/&",
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 200);
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&response.body).unwrap()["access_token"],
        "synthetic"
    );
}
#[tokio::test]
async fn refresh_refuses_redirect_and_bounds_response() {
    for response in [
        ResponseTemplate::new(302).insert_header("Location", "/target"),
        ResponseTemplate::new(200).set_body_raw("x".repeat(1_048_577), "text/plain"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/token"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
        let error = noko_plugin_youtube_core::oauth::refresh(
            &transport,
            "id",
            "synthetic-secret",
            "synthetic-refresh",
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
        assert!(matches!(
            error,
            OAuthError::RedirectRefused | OAuthError::ResponseTooLarge
        ));
        assert!(!format!("{error:?}").contains("synthetic-secret"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn invalid_grant_is_returned_with_redacted_debug_and_no_optional_secret() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .and(body_string(
            "client_id=id&grant_type=refresh_token&refresh_token=synthetic-refresh",
        ))
        .respond_with(ResponseTemplate::new(400).set_body_raw(
            r#"{"error":"invalid_grant","error_description":"synthetic-refresh"}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let response = noko_plugin_youtube_core::oauth::refresh(
        &transport,
        "id",
        "",
        "synthetic-refresh",
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 400);
    assert!(!format!("{response:?}").contains("synthetic-refresh"));
}
