use noko_google_auth::{OAuthClient, OAuthClientError, SecretString};
use noko_oauth::HttpxOAuthTransport;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn invalid_rapt_is_classified_before_truncation() {
    let server = MockServer::start().await;
    let body = format!(
        "{{\"error\":\"invalid_grant\",\"error_description\":\"provider-note secret-value {}\",\"error_subtype\":\"invalid_rapt\"}}",
        "x".repeat(2000)
    );
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(400).set_body_raw(body, "application/json"))
        .mount(&server)
        .await;
    let client = OAuthClient::new(
        Arc::new(HttpxOAuthTransport::new()),
        format!("{}/token", server.uri()),
    );
    let error = client
        .refresh_token(
            "client",
            &SecretString::new("secret-value"),
            &SecretString::new("refresh-value"),
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert!(!format!("{error:?}").contains("secret-value"));
    match error {
        OAuthClientError::ReauthRequired(detail) => {
            assert_eq!(detail.oauth_error, "invalid_grant");
            assert_eq!(detail.oauth_error_subtype.as_deref(), Some("invalid_rapt"));
            assert!(detail.reauthentication_required);
            assert!(!detail.automatic_retry);
            assert!(detail.diagnostic.chars().count() <= 500);
            assert!(detail.diagnostic.contains("provider-note"));
            assert!(detail.diagnostic.contains("[REDACTED]"));
        }
        other => panic!("unexpected {other:?}"),
    }
}

#[tokio::test]
async fn refuses_redirect_without_following() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(
            ResponseTemplate::new(302)
                .insert_header("Location", format!("{}/target", server.uri())),
        )
        .mount(&server)
        .await;
    let client = OAuthClient::new(
        Arc::new(HttpxOAuthTransport::new()),
        format!("{}/token", server.uri()),
    );
    let error = client
        .refresh_token(
            "client",
            &SecretString::new("secret-value"),
            &SecretString::new("refresh-value"),
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert!(matches!(error, OAuthClientError::RedirectRefused));
    assert!(!format!("{error:?}").contains("secret-value"));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
