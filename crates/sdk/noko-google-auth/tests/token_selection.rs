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
async fn selection_honors_precedence_and_revocation() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = Arc::new(FsafePrivateStorage::default());
    let stored = base.join("stored");
    let legacy = base.join("legacy");
    let sentinel = base.join("revoked");
    storage.write(&stored, b"stored").unwrap();
    storage.write(&legacy, b"legacy").unwrap();
    let selection = |explicit| ProviderSelection {
        explicit,
        stored_path: stored.clone(),
        legacy_path: legacy.clone(),
        revocation_sentinel: sentinel.clone(),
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
    let (source, provider) = select_provider(selection(None)).await.unwrap();
    assert_eq!(source, TokenSource::Legacy);
    assert_eq!(
        provider.token(false).await.unwrap().expose_secret(),
        "legacy"
    );
    assert_eq!(storage.read(&stored).unwrap(), b"legacy");
    assert_eq!(storage.read(&legacy).unwrap(), b"legacy");
    assert!(storage.exists(&sentinel).unwrap());
    storage.delete(&stored).unwrap();
    assert!(matches!(
        select_provider(selection(None)).await,
        Err(AuthError::AuthRequired)
    ));
}

struct FailSecondWrite(std::sync::atomic::AtomicUsize);
impl noko_google_auth::storage::StorageHooks for FailSecondWrite {
    fn before_credential_fchmod(&self) -> std::io::Result<()> {
        if self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 1 {
            Err(std::io::Error::other("injected publication failure"))
        } else {
            Ok(())
        }
    }
}

#[tokio::test]
async fn failed_migration_remains_revoked_without_deleting_legacy() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let legacy = base.join("legacy");
    let stored = base.join("stored");
    let sentinel = base.join("sentinel");
    FsafePrivateStorage::default()
        .write(&legacy, b"legacy")
        .unwrap();
    let storage = Arc::new(FsafePrivateStorage::with_hooks(
        Arc::new(noko_google_auth::storage::FsafeAclProbe),
        Arc::new(FailSecondWrite(std::sync::atomic::AtomicUsize::new(0))),
    ));
    let selection = || ProviderSelection {
        explicit: None,
        stored_path: stored.clone(),
        legacy_path: legacy.clone(),
        revocation_sentinel: sentinel.clone(),
        storage: storage.clone(),
        codec: Arc::new(Codec),
        clock: Arc::new(noko_clock::FakeClock::new(
            chrono::DateTime::from_timestamp(1, 0).unwrap(),
        )),
        cancel: CancellationToken::new(),
    };
    assert!(matches!(
        select_provider(selection()).await,
        Err(AuthError::AuthRequired)
    ));
    assert_eq!(std::fs::read(&legacy).unwrap(), b"legacy");
    assert!(sentinel.exists());
    assert!(!stored.exists());
    assert!(matches!(
        select_provider(selection()).await,
        Err(AuthError::AuthRequired)
    ));
}
