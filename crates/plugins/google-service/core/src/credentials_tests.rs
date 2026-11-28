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
            canonical: "/missing/canonical".into(),
            legacy: "/missing/legacy".into(),
            revoked: false,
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

#[tokio::test]
async fn canonical_credential_precedes_legacy_credential() {
    use crate::credentials::CredentialSelection;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().expect("tempdir");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).expect("mode");
    let root = std::fs::canonicalize(dir.path()).expect("canonical path");
    let storage = Arc::new(FsafePrivateStorage::default());
    let canonical = root.join("canonical");
    let legacy = root.join("legacy");
    storage
        .write(
            &canonical,
            br#"{"access_token":"canonical-token","expires_at":10000}"#,
        )
        .expect("canonical");
    storage
        .write(
            &legacy,
            br#"{"access_token":"legacy-token","expires_at":10000}"#,
        )
        .expect("legacy");
    let transport = failure_transport();
    let provider = ServiceCredentialProvider::select(
        &noko_tool_kit::EnvMap::new(),
        None,
        CredentialSelection {
            storage,
            canonical,
            legacy,
            revoked: false,
            client_id: "client".into(),
            client_secret: SecretString::new("client-secret"),
            scope: "scope".into(),
            oauth: oauth(transport.clone()),
        },
    )
    .expect("provider");
    assert_eq!(
        provider
            .token(false, 100, CancellationToken::new())
            .await
            .expect("token")
            .expose_secret(),
        "canonical-token"
    );
    assert_eq!(transport.count.load(Ordering::SeqCst), 0);
}
