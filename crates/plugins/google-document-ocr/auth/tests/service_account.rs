use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use chrono::{DateTime, Utc};
use noko_clock::FakeClock;
use noko_google_auth::{OAuthClient, http_auth::TokenProvider};
use noko_oauth::{HttpTransport, OAuthError, TokenRequest, TokenResponse};
use noko_plugin_gocr_auth::ServiceAccountProvider;
use tokio_util::sync::CancellationToken;

const KEY: &str =
    include_str!("../../../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem");

#[derive(Default)]
struct MockTransport {
    requests: Mutex<Vec<TokenRequest>>,
}
impl HttpTransport for MockTransport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        self.requests.lock().unwrap().push(request);
        Box::pin(async {
            Ok(TokenResponse {
                status: 200,
                body: br#"{"access_token":"token","expires_in":120}"#.to_vec(),
            })
        })
    }
}

#[tokio::test]
async fn jwt_claims_and_refresh_margin_are_enforced() {
    let transport = Arc::new(MockTransport::default());
    let clock = Arc::new(FakeClock::new(
        DateTime::<Utc>::from_timestamp(1_700_000_000, 0).unwrap(),
    ));
    let json = serde_json::json!({"client_email":"service@example.invalid","private_key":KEY,"private_key_id":"key"});
    let provider = ServiceAccountProvider::from_json(
        &serde_json::to_vec(&json).unwrap(),
        OAuthClient::new(transport.clone(), "https://oauth2.googleapis.com/token"),
        clock.clone(),
        CancellationToken::new(),
    )
    .unwrap();
    provider.token(false).await.unwrap();
    provider.token(false).await.unwrap();
    {
        let requests = transport.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        let assertion = requests[0]
            .form
            .iter()
            .find(|(key, _)| key == "assertion")
            .unwrap()
            .1
            .as_str();
        let payload = assertion.split('.').nth(1).unwrap();
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload).unwrap()).unwrap();
        assert_eq!(
            claims["exp"].as_i64().unwrap() - claims["iat"].as_i64().unwrap(),
            3600
        );
        assert_eq!(claims["aud"], "https://oauth2.googleapis.com/token");
        assert_eq!(
            claims["scope"],
            "https://www.googleapis.com/auth/cloud-platform"
        );
    }
    clock.advance(Duration::from_secs(60));
    provider.token(false).await.unwrap();
    assert_eq!(transport.requests.lock().unwrap().len(), 2);
}
