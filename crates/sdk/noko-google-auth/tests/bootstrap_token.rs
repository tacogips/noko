#![cfg(unix)]
use noko_google_auth::{
    SecretString,
    bootstrap::select_google_token_provider,
    env::{ProfileName, TokenSource},
    error::AuthError,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, GoogleOAuthTokenCodec, ProviderSelection},
};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

fn selection() -> ProviderSelection {
    let clock = Arc::new(noko_clock::SystemClock);
    let codec = GoogleOAuthTokenCodec::new(
        "client".into(),
        None,
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        clock.clone(),
    )
    .unwrap();
    ProviderSelection {
        explicit: None,
        stored_path: "/missing/stored".into(),
        legacy_path: "/missing/legacy".into(),
        revocation_sentinel: "/missing/sentinel".into(),
        storage: Arc::new(FsafePrivateStorage::default()),
        codec: Arc::new(codec),
        clock,
        cancel: CancellationToken::new(),
    }
}
#[tokio::test]
async fn explicit_profile_token_is_used_and_never_refreshes() {
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("NOKO_GMAIL_ACCESS_TOKEN".into(), "outer".into());
    env.insert(
        "NOKO_GMAIL_CREDENTIAL_DEV_ACCESS_TOKEN".into(),
        "inner".into(),
    );
    let profile = ProfileName::parse("dev").unwrap();
    let (source, provider) =
        select_google_token_provider(&env, GoogleProduct::Gmail, Some(&profile), selection())
            .await
            .unwrap();
    assert_eq!(source, TokenSource::Explicit);
    assert!(!provider.refreshable());
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "inner"
    );
}
#[tokio::test]
async fn unsupported_explicit_source_cannot_fall_back_to_stored() {
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert("NOKO_GMAIL_SERVICE_ACCOUNT_JSON".into(), "{}".into());
    assert!(matches!(
        select_google_token_provider(&env, GoogleProduct::Gmail, None, selection()).await,
        Err(AuthError::Config)
    ));
    let _ = SecretString::new("not used");
}

#[tokio::test]
async fn inline_token_store_is_explicit_and_read_only() {
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_GMAIL_TOKEN_STORE_JSON".into(),
        r#"{"access_token":"external"}"#.into(),
    );
    let (source, provider) =
        select_google_token_provider(&env, GoogleProduct::Gmail, None, selection())
            .await
            .unwrap();
    assert_eq!(source, TokenSource::Explicit);
    assert!(!provider.refreshable());
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "external"
    );
    env.insert("NOKO_GMAIL_TOKEN_STORE_JSON".into(), "{}".into());
    assert!(matches!(
        select_google_token_provider(&env, GoogleProduct::Gmail, None, selection()).await,
        Err(AuthError::AuthRequired)
    ));
}

struct RefreshCodec(std::sync::atomic::AtomicUsize);
impl noko_google_auth::storage::StoredTokenCodec for RefreshCodec {
    fn decode(&self, data: &[u8]) -> Result<(SecretString, u64), AuthError> {
        let value: serde_json::Value =
            serde_json::from_slice(data).map_err(|_| AuthError::Config)?;
        Ok((
            SecretString::new(value["access_token"].as_str().ok_or(AuthError::Config)?),
            value["expires_at"].as_u64().ok_or(AuthError::Config)?,
        ))
    }
    fn refresh<'a>(
        &'a self,
        _: Vec<u8>,
        _: CancellationToken,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, AuthError>> + Send + 'a>>
    {
        Box::pin(async move {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(
                br#"{"access_token":"renewed","expires_at":9999999999,"refresh_token":"r"}"#
                    .to_vec(),
            )
        })
    }
}
#[tokio::test]
async fn explicit_refresh_stays_in_memory() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let mut env = noko_tool_kit::EnvMap::new();
    let json = r#"{"access_token":"old","expires_at":1,"refresh_token":"r"}"#;
    env.insert("NOKO_GMAIL_TOKEN_STORE_JSON".into(), json.into());
    let codec = Arc::new(RefreshCodec(AtomicUsize::new(0)));
    let mut selection = selection();
    selection.codec = codec.clone();
    let (source, provider) =
        select_google_token_provider(&env, GoogleProduct::Gmail, None, selection)
            .await
            .unwrap();
    assert_eq!(source, TokenSource::Explicit);
    assert!(provider.refreshable());
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "renewed"
    );
    assert_eq!(codec.0.load(Ordering::SeqCst), 1);
    assert_eq!(env.get("NOKO_GMAIL_TOKEN_STORE_JSON").unwrap(), json);
}
