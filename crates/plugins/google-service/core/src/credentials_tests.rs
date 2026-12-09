use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

use noko_google_auth::{
    OAuthClient, SecretString,
    storage::{FsafePrivateStorage, PrivateStorage},
};
use noko_oauth::{HttpTransport, OAuthError, TokenRequest, TokenResponse};
use tokio_util::sync::CancellationToken;

use crate::credentials::{ServiceCredentialProvider, ServiceError};

struct FakeTransport {
    count: AtomicUsize,
    status: u16,
    body: Vec<u8>,
}
impl HttpTransport for FakeTransport {
    fn post_form<'a>(
        &'a self,
        _request: TokenRequest,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        self.count.fetch_add(1, Ordering::SeqCst);
        Box::pin(async move {
            Ok(TokenResponse {
                status: self.status,
                body: self.body.clone(),
            })
        })
    }
}

fn failure_transport() -> Arc<FakeTransport> {
    Arc::new(FakeTransport {
        count: AtomicUsize::new(0), status: 400,
        body: serde_json::json!({ "error": "invalid_grant", "error_subtype": "invalid_rapt", "error_description": format!("{} refresh-secret client-secret", "x".repeat(2000)) }).to_string().into_bytes(),
    })
}
fn oauth(transport: Arc<FakeTransport>) -> OAuthClient {
    OAuthClient::new(transport, "https://example.invalid/token")
}
fn stored() -> Vec<u8> {
    br#"{"access_token":"old-token","refresh_token":"refresh-secret","expires_at":1}"#.to_vec()
}
fn assert_reauth(error: ServiceError) {
    let detail = error.envelope_detail().expect("reauth detail");
    assert_eq!(
        detail,
        serde_json::json!({"oauthError":"invalid_grant","oauthErrorSubtype":"invalid_rapt","reauthenticationRequired":true,"automaticRetry":false})
    );
    let display = format!("{error:?} {error}");
    assert!(!display.contains("refresh-secret"));
    assert!(!display.contains("client-secret"));
}

#[tokio::test]
async fn external_long_invalid_rapt_is_structured_and_not_retried() {
    let transport = failure_transport();
    let provider = ServiceCredentialProvider::external(
        stored(),
        "client".into(),
        SecretString::new("client-secret"),
        oauth(transport.clone()),
    )
    .expect("provider");
    let error = provider
        .token(false, 100, CancellationToken::new())
        .await
        .expect_err("refresh must fail");
    assert_reauth(error);
    assert_eq!(transport.count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn persisted_long_invalid_rapt_never_mutates_token_file() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().expect("tempdir");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).expect("mode");
    let path = std::fs::canonicalize(dir.path())
        .expect("canonical path")
        .join("token.json");
    let storage = Arc::new(FsafePrivateStorage::default());
    let original = stored();
    storage.write(&path, &original).expect("write token");
    let transport = failure_transport();
    let provider = ServiceCredentialProvider::persisted(
        storage.clone(),
        path.clone(),
        "client".into(),
        SecretString::new("client-secret"),
        oauth(transport.clone()),
    );
    let error = provider
        .token(false, 100, CancellationToken::new())
        .await
        .expect_err("refresh must fail");
    assert_reauth(error);
    assert_eq!(transport.count.load(Ordering::SeqCst), 1);
    assert_eq!(storage.read(&path).expect("read token"), original);
}

#[tokio::test]
async fn external_successful_refresh_is_cached_in_memory() {
    let transport = Arc::new(FakeTransport {
        count: AtomicUsize::new(0),
        status: 200,
        body: br#"{"access_token":"new-token","expires_in":3600}"#.to_vec(),
    });
    let provider = ServiceCredentialProvider::external(
        stored(),
        "client".into(),
        SecretString::new("client-secret"),
        oauth(transport.clone()),
    )
    .expect("provider");
    for _ in 0..2 {
        let token = provider
            .token(false, 100, CancellationToken::new())
            .await
            .expect("token");
        assert_eq!(token.expose_secret(), "new-token");
    }
    assert_eq!(transport.count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn external_access_only_document_never_refreshes() {
    let transport = failure_transport();
    let provider = ServiceCredentialProvider::external(
        br#"{"access_token":"static-token"}"#.to_vec(),
        "client".into(),
        SecretString::new("client-secret"),
        oauth(transport.clone()),
    )
    .expect("provider");
    let token = provider
        .token(true, 100, CancellationToken::new())
        .await
        .expect("token");
    assert_eq!(token.expose_secret(), "static-token");
    assert_eq!(transport.count.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn explicit_profile_token_takes_precedence_without_reading_storage() {
    use crate::credentials::CredentialSelection;
    use noko_google_auth::env::ProfileName;
    let mut environment = noko_tool_kit::EnvMap::new();
    environment.insert(
        "NOKO_GOOGLE_SERVICE_ACCESS_TOKEN".into(),
        "product-token".into(),
    );
    environment.insert(
        "NOKO_GOOGLE_SERVICE_CREDENTIAL_WORK_ACCESS_TOKEN".into(),
        "profile-token".into(),
    );
    let transport = failure_transport();
    let selected = ServiceCredentialProvider::select(
        &environment,
        Some(&ProfileName::parse("work").expect("profile")),
        CredentialSelection {
            storage: Arc::new(FsafePrivateStorage::default()),
            stored: "/missing/token.json".into(),
            client_id: "client".into(),
            client_secret: SecretString::new("client-secret"),
            scope: "scope".into(),
            oauth: oauth(transport.clone()),
        },
    )
    .expect("selected");
    let token = selected
        .token(false, 100, CancellationToken::new())
        .await
        .expect("token");
    assert_eq!(token.expose_secret(), "profile-token");
    assert_eq!(transport.count.load(Ordering::SeqCst), 0);
}

struct AssertionTransport(std::sync::Mutex<Vec<String>>);
impl HttpTransport for AssertionTransport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        let assertion = request
            .form
            .into_iter()
            .find(|(name, _)| name == "assertion")
            .expect("assertion")
            .1;
        self.0.lock().expect("lock").push(assertion);
        Box::pin(async {
            Ok(TokenResponse {
                status: 200,
                body: br#"{"access_token":"signed-token","expires_in":3600}"#.to_vec(),
            })
        })
    }
}

#[tokio::test]
async fn service_account_signs_claims_in_process_and_caches_token() {
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    let transport = Arc::new(AssertionTransport(std::sync::Mutex::new(Vec::new())));
    let key = include_str!("../../../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem");
    let data = serde_json::json!({"client_email":"service@example.invalid", "private_key":key, "private_key_id":"key-id"}).to_string();
    let provider = ServiceCredentialProvider::service_account(
        data.as_bytes(),
        "scope-a".into(),
        OAuthClient::new(transport.clone(), "https://example.invalid/token"),
    )
    .expect("provider");
    for _ in 0..2 {
        assert_eq!(
            provider
                .token(false, 100, CancellationToken::new())
                .await
                .expect("token")
                .expose_secret(),
            "signed-token"
        );
    }
    let requests = transport.0.lock().expect("lock");
    assert_eq!(requests.len(), 1);
    let parts: Vec<_> = requests[0].split('.').collect();
    assert_eq!(parts.len(), 3);
    let claims: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).expect("base64")).expect("claims");
    assert_eq!(claims["aud"], "https://oauth2.googleapis.com/token");
    assert_eq!(claims["scope"], "scope-a");
    assert_eq!(claims["iat"], 100);
    assert_eq!(claims["exp"], 3700);
}

fn select_stored(
    stored: std::path::PathBuf,
    transport: Arc<FakeTransport>,
) -> Result<ServiceCredentialProvider, ServiceError> {
    ServiceCredentialProvider::select(
        &noko_tool_kit::EnvMap::new(),
        None,
        crate::credentials::CredentialSelection {
            storage: Arc::new(FsafePrivateStorage::default()),
            stored,
            client_id: "client".into(),
            client_secret: SecretString::new("client-secret"),
            scope: "scope".into(),
            oauth: oauth(transport),
        },
    )
}

fn private_tempdir() -> (tempfile::TempDir, std::path::PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().expect("tempdir");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).expect("mode");
    let root = std::fs::canonicalize(dir.path()).expect("canonical path");
    (dir, root)
}

#[tokio::test]
async fn stored_token_is_selected_without_explicit_credential() {
    let (_dir, root) = private_tempdir();
    let path = root.join("token.json");
    FsafePrivateStorage::default()
        .write(
            &path,
            br#"{"access_token":"stored-token","expires_at":10000}"#,
        )
        .expect("write token");
    let transport = failure_transport();
    let provider = select_stored(path, transport.clone()).expect("provider");
    assert_eq!(
        provider
            .token(false, 100, CancellationToken::new())
            .await
            .expect("token")
            .expose_secret(),
        "stored-token"
    );
    assert_eq!(transport.count.load(Ordering::SeqCst), 0);
}

#[test]
fn missing_stored_token_is_an_invalid_credential() {
    let (_dir, root) = private_tempdir();
    let result = select_stored(root.join("token.json"), failure_transport());
    assert!(matches!(result, Err(ServiceError::InvalidCredential)));
}

// These tests use the production HTTP transport against a synthetic loopback token endpoint.
async fn wire_provider(
    response: wiremock::ResponseTemplate,
) -> (wiremock::MockServer, ServiceCredentialProvider) {
    use wiremock::{
        Mock, MockServer,
        matchers::{method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(response)
        .mount(&server)
        .await;
    let oauth = OAuthClient::new(
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        format!("{}/token", server.uri()),
    );
    let provider = ServiceCredentialProvider::external(
        stored(),
        "client + id".into(),
        SecretString::new("client+secret &"),
        oauth,
    )
    .expect("provider");
    (server, provider)
}

async fn wire_form(server: &wiremock::MockServer) -> std::collections::HashMap<String, String> {
    let requests = server.received_requests().await.expect("request log");
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(
        request
            .headers
            .get("content-type")
            .expect("content type")
            .to_str()
            .expect("header"),
        "application/x-www-form-urlencoded"
    );
    assert_eq!(
        request
            .headers
            .get("accept")
            .expect("accept")
            .to_str()
            .expect("header"),
        "application/json"
    );
    url::form_urlencoded::parse(&request.body)
        .into_owned()
        .collect()
}

#[tokio::test]
async fn refresh_grant_round_trips_form_and_caches_response() {
    let (server, provider) = wire_provider(wiremock::ResponseTemplate::new(200).set_body_json(serde_json::json!({"access_token":"wire-token", "refresh_token":"rotated-token", "expires_in":3600}))).await;
    for _ in 0..2 {
        assert_eq!(
            provider
                .token(false, 100, CancellationToken::new())
                .await
                .expect("refresh")
                .expose_secret(),
            "wire-token"
        );
    }
    let form = wire_form(&server).await;
    assert_eq!(form.len(), 4);
    assert_eq!(form["grant_type"], "refresh_token");
    assert_eq!(form["client_id"], "client + id");
    assert_eq!(form["client_secret"], "client+secret &");
    assert_eq!(form["refresh_token"], "refresh-secret");
}

#[tokio::test]
async fn refresh_grant_rejects_invalid_rapt_over_wire() {
    let (server, provider) = wire_provider(wiremock::ResponseTemplate::new(400).set_body_json(serde_json::json!({"error":"invalid_grant", "error_subtype":"invalid_rapt", "error_description":"refresh-secret client+secret &"}))).await;
    let error = provider
        .token(false, 100, CancellationToken::new())
        .await
        .expect_err("rejected grant");
    assert_reauth(error);
    let form = wire_form(&server).await;
    assert_eq!(form["grant_type"], "refresh_token");
}

#[tokio::test]
async fn service_account_grant_sends_signed_assertion_and_handles_response() {
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            serde_json::json!({"access_token":"wire-signed-token", "expires_in":3600}),
        ))
        .mount(&server)
        .await;
    let key = include_str!("../../../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem");
    let data = serde_json::json!({"client_email":"service@example.invalid", "private_key":key, "private_key_id":"key-id"}).to_string();
    let oauth = OAuthClient::new(
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        format!("{}/token", server.uri()),
    );
    let provider =
        ServiceCredentialProvider::service_account(data.as_bytes(), "scope-a".into(), oauth)
            .expect("provider");
    for _ in 0..2 {
        assert_eq!(
            provider
                .token(false, 100, CancellationToken::new())
                .await
                .expect("grant")
                .expose_secret(),
            "wire-signed-token"
        );
    }
    let form = wire_form(&server).await;
    assert_eq!(form.len(), 2);
    assert_eq!(
        form["grant_type"],
        "urn:ietf:params:oauth:grant-type:jwt-bearer"
    );
    let parts: Vec<_> = form["assertion"].split('.').collect();
    assert_eq!(parts.len(), 3);
    let claims: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).expect("base64")).expect("claims");
    assert_eq!(claims["iss"], "service@example.invalid");
    assert_eq!(claims["aud"], "https://oauth2.googleapis.com/token");
    assert_eq!(claims["scope"], "scope-a");
    assert_eq!(claims["iat"], 100);
    assert_eq!(claims["exp"], 3700);
    assert!(
        !URL_SAFE_NO_PAD
            .decode(parts[2])
            .expect("signature")
            .is_empty()
    );
}

#[tokio::test]
async fn service_account_grant_rejects_provider_error_over_wire() {
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(
            ResponseTemplate::new(400).set_body_json(serde_json::json!({"error":"invalid_grant"})),
        )
        .mount(&server)
        .await;
    let key = include_str!("../../../../sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem");
    let data = serde_json::json!({"client_email":"service@example.invalid", "private_key":key})
        .to_string();
    let oauth = OAuthClient::new(
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        format!("{}/token", server.uri()),
    );
    let provider =
        ServiceCredentialProvider::service_account(data.as_bytes(), "scope-a".into(), oauth)
            .expect("provider");
    assert!(matches!(
        provider.token(false, 100, CancellationToken::new()).await,
        Err(ServiceError::OAuth)
    ));
    let form = wire_form(&server).await;
    assert_eq!(
        form["grant_type"],
        "urn:ietf:params:oauth:grant-type:jwt-bearer"
    );
}

#[tokio::test]
async fn refresh_grant_rejects_malformed_success_response() {
    let (server, provider) =
        wire_provider(wiremock::ResponseTemplate::new(200).set_body_string("not json")).await;
    assert!(matches!(
        provider.token(false, 100, CancellationToken::new()).await,
        Err(ServiceError::OAuth)
    ));
    assert_eq!(wire_form(&server).await["grant_type"], "refresh_token");
}
