#![cfg(unix)]
use noko_google_auth::{
    SecretString,
    env::TokenSource,
    error::AuthError,
    storage::{
        FsafePrivateStorage, PrivateStorage, ProviderSelection, StoredTokenCodec, select_provider,
    },
};
use std::{os::unix::fs::PermissionsExt, sync::Arc};
use tokio_util::sync::CancellationToken;

struct Codec;
impl StoredTokenCodec for Codec {
    fn decode(&self, data: &[u8]) -> Result<(SecretString, u64), AuthError> {
        Ok((
            SecretString::new(std::str::from_utf8(data).map_err(|_| AuthError::AuthRequired)?),
            u64::MAX,
        ))
    }
    fn refresh<'a>(
        &'a self,
        _: Vec<u8>,
        _: CancellationToken,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, AuthError>> + Send + 'a>>
    {
        Box::pin(async { Err(AuthError::AuthRequired) })
    }
}

#[tokio::test]
async fn selection_honors_precedence_and_never_migrates_legacy_files() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = Arc::new(FsafePrivateStorage::default());
    let stored = base.join("noko-gmail/token.json");
    let legacy = base.join("gmail-gateway/token.json");
    storage.write(&stored, b"stored").unwrap();
    storage.write(&legacy, b"legacy").unwrap();
    let selection = |explicit| ProviderSelection {
        explicit,
        stored_path: stored.clone(),
        storage: storage.clone(),
        codec: Arc::new(Codec),
        clock: Arc::new(noko_clock::FakeClock::new(
            chrono::DateTime::from_timestamp(1, 0).unwrap(),
        )),
        cancel: CancellationToken::new(),
    };
    let (source, provider) = select_provider(selection(Some(SecretString::new(""))))
        .await
        .unwrap();
    assert_eq!(source, TokenSource::Explicit);
    assert_eq!(provider.token(false).await.unwrap().expose_secret(), "");
    let (source, provider) = select_provider(selection(None)).await.unwrap();
    assert_eq!(source, TokenSource::Stored);
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "stored"
    );
    storage.delete(&stored).unwrap();
    assert!(matches!(
        select_provider(selection(None)).await,
        Err(AuthError::AuthRequired)
    ));
    assert!(!storage.exists(&stored).unwrap());
    assert_eq!(storage.read(&legacy).unwrap(), b"legacy");
}
