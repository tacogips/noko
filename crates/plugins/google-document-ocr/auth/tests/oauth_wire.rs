use std::{future::Future, pin::Pin, sync::Arc};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, Utc};
use noko_clock::FakeClock;
use noko_google_auth::{
    OAuthClient,
    http_auth::TokenProvider,
    storage::{FsafePrivateStorage, PrivateStorage},
};
use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, TokenRequest, TokenResponse};
use noko_plugin_gocr_auth::{ServiceAccountProvider, revoke_stored_token};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const KEY: &str =
    include_str!("../../../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem");
const REVOKE_URI: &str = "https://oauth2.googleapis.com/revoke";

// Only the test transport changes the destination; all request construction remains production code.
struct LoopbackRevoke {
    destination: String,
    inner: HttpxOAuthTransport,
}
impl LoopbackRevoke {
    fn new(server: &MockServer) -> Self {
        assert!(server.address().ip().is_loopback());
        Self {
            destination: format!("{}/revoke", server.uri()),
            inner: HttpxOAuthTransport::new(),
        }
    }
}
impl HttpTransport for LoopbackRevoke {
    fn post_form<'a>(
        &'a self,
        mut request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        assert_eq!(request.url, REVOKE_URI);
        request.url.clone_from(&self.destination);
        self.inner.post_form(request, cancel)
    }
}

fn provider(server: &MockServer) -> ServiceAccountProvider {
    assert!(server.address().ip().is_loopback());
    let raw = serde_json::json!({"client_email":"service@example.invalid", "private_key":KEY, "private_key_id":"test-key"});
    let clock = Arc::new(FakeClock::new(
        DateTime::<Utc>::from_timestamp(1_700_000_000, 0).unwrap(),
    ));
    ServiceAccountProvider::from_json(
        &serde_json::to_vec(&raw).unwrap(),
        OAuthClient::new(
            Arc::new(HttpxOAuthTransport::new()),
            format!("{}/token", server.uri()),
        ),
        clock,
        CancellationToken::new(),
    )
    .unwrap()
}

#[tokio::test]
async fn service_account_grant_runs_over_http_and_rejects_invalid_responses() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            serde_json::json!({"access_token":"synthetic-access", "expires_in":120}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    let account = provider(&server);
    assert_eq!(
        account.token(false).await.unwrap().expose_secret(),
        "synthetic-access"
    );
    assert_eq!(
        account.token(false).await.unwrap().expose_secret(),
        "synthetic-access"
    );
    let requests = server.received_requests().await.unwrap();
    let request = &requests[0];
    assert_eq!(
        request
            .headers
            .get("content-type")
            .unwrap()
            .to_str()
            .unwrap(),
        "application/x-www-form-urlencoded"
    );
    let body = std::str::from_utf8(&request.body).unwrap();
    let fields: Vec<_> = url::form_urlencoded::parse(body.as_bytes())
        .into_owned()
        .collect();
    assert_eq!(fields.len(), 2);
    assert_eq!(
        fields[1],
        (
            "grant_type".into(),
            "urn:ietf:params:oauth:grant-type:jwt-bearer".into()
        )
    );
    assert!(body.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer"));
    assert_eq!(fields[0].0, "assertion");
    let payload = fields[0].1.split('.').nth(1).unwrap();
    let claims: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload).unwrap()).unwrap();
    assert_eq!(claims["aud"], "https://oauth2.googleapis.com/token");
    assert_eq!(claims["iss"], "service@example.invalid");
    assert_eq!(
        claims["exp"].as_i64().unwrap() - claims["iat"].as_i64().unwrap(),
        3600
    );
    drop(requests);

    for response in [
        ResponseTemplate::new(200)
            .set_body_string(r#"{"access_token":"synthetic-access","expires_in":0}"#),
        ResponseTemplate::new(200).set_body_string("invalid"),
        ResponseTemplate::new(200).set_body_bytes(vec![b'x'; 1_048_577]),
        ResponseTemplate::new(400)
            .set_body_string(r#"{"error":"invalid_grant","access_token":"synthetic-secret"}"#),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/token"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let error = provider(&server).token(false).await.unwrap_err();
        assert!(!format!("{error:?}").contains("synthetic-secret"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(
            ResponseTemplate::new(302)
                .insert_header("Location", format!("{}/follow", server.uri())),
        )
        .expect(1)
        .mount(&server)
        .await;
    assert!(provider(&server).token(false).await.is_err());
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn stored_revoke_posts_encoded_refresh_and_fails_closed_on_redirect() {
    for status in [200, 302, 400] {
        let server = MockServer::start().await;
        let response = ResponseTemplate::new(status)
            .insert_header("Location", format!("{}/follow", server.uri()))
            .set_body_string("synthetic-refresh +/&");
        Mock::given(method("POST"))
            .and(path("/revoke"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("profile");
        let storage = FsafePrivateStorage::default();
        let raw = br#"{"access_token":"synthetic-access","refresh_token":"synthetic-refresh +/&"}"#;
        storage.write(&dir.join("token.json"), raw).unwrap();
        let result = revoke_stored_token(
            &storage,
            &dir,
            &LoopbackRevoke::new(&server),
            CancellationToken::new(),
        )
        .await;
        assert_eq!(result.is_ok(), status == 200);
        if let Err(error) = result {
            assert!(!format!("{error:?}").contains("synthetic-refresh"));
        }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].body, b"token=synthetic-refresh%20%2B%2F%26");
        assert_eq!(
            requests[0]
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap(),
            "application/x-www-form-urlencoded"
        );
        if status == 200 {
            assert!(storage.read(&dir.join("token.json")).is_err());
        } else {
            assert_eq!(storage.read(&dir.join("token.json")).unwrap(), raw);
        }
    }
}
