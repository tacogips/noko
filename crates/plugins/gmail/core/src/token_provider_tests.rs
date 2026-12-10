use super::*;
use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};
use std::{
    os::unix::fs::PermissionsExt,
    sync::atomic::{AtomicBool, Ordering},
};

struct FailOnce {
    point: FaultPoint,
    fired: AtomicBool,
}
impl FaultHooks for FailOnce {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        if point == self.point && !self.fired.swap(true, Ordering::SeqCst) {
            return Err(FsafeError::FaultInjected(point, path.to_owned()));
        }
        Ok(())
    }
}
struct Codec {
    replace: Option<PathBuf>,
    cancel: bool,
}
impl StoredTokenCodec for Codec {
    fn decode(&self, data: &[u8]) -> Result<(SecretString, u64), AuthError> {
        let token = std::str::from_utf8(data).map_err(|_| AuthError::AuthRequired)?;
        Ok((SecretString::new(token), 0))
    }
    fn refresh<'a>(
        &'a self,
        _: Vec<u8>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<Vec<u8>, AuthError>> + Send + 'a>> {
        Box::pin(async move {
            if let Some(path) = &self.replace {
                std::fs::rename(path, path.with_extension("original")).unwrap();
                std::fs::write(path, b"other").unwrap();
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
            if self.cancel {
                cancel.cancel();
            }
            Ok(b"new".to_vec())
        })
    }
}
fn fixture(
    point: Option<FaultPoint>,
    concurrent: bool,
    cancel: bool,
) -> (tempfile::TempDir, JournaledTokenProvider) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::create_dir(dir.path().join("locks")).unwrap();
    std::fs::set_permissions(
        dir.path().join("locks"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let path = dir.path().canonicalize().unwrap().join("token");
    std::fs::write(&path, b"old").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let root = Root::open(path.parent().unwrap(), true, None).unwrap();
    let locks = root.open_dir("locks").unwrap();
    let hooks = point.map(|point| {
        Arc::new(FailOnce {
            point,
            fired: AtomicBool::new(false),
        }) as Arc<dyn FaultHooks>
    });
    let store = Arc::new(TokenStore::new(root, locks, "token", hooks).unwrap());
    let provider = JournaledTokenProvider::new(
        store,
        Arc::new(FsafePrivateStorage::default()),
        path.clone(),
        dir.path().join(".migration-complete"),
        Arc::new(Codec {
            replace: concurrent.then_some(path),
            cancel,
        }),
        Arc::new(noko_clock::SystemClock),
        CancellationToken::new(),
    );
    (dir, provider)
}
#[tokio::test]
async fn refresh_crashes_recover_and_cleanup() {
    for point in [
        FaultPoint::AfterTempWrite,
        FaultPoint::BeforeRename,
        FaultPoint::AfterRename,
        FaultPoint::BeforeDirSync,
        FaultPoint::BeforeVerification,
        FaultPoint::LeafFile,
    ] {
        let (dir, provider) = fixture(Some(point), false, false);
        assert!(provider.token(true).await.is_err());
        provider.store.recover().unwrap();
        provider.store.recover().unwrap();
        let expected = if matches!(
            point,
            FaultPoint::AfterTempWrite | FaultPoint::BeforeRename | FaultPoint::AfterRename
        ) {
            b"old"
        } else {
            b"new"
        };
        assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), expected);
        for suffix in ["old", "new", "journal"] {
            assert!(!dir.path().join(format!(".token.{suffix}")).exists());
        }
    }
}
#[tokio::test]
async fn concurrent_replacement_and_cancellation_preserve_credential() {
    let (dir, provider) = fixture(None, true, false);
    assert!(provider.token(true).await.is_err());
    assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"other");
    assert_eq!(
        std::fs::read(dir.path().join("token.original")).unwrap(),
        b"old"
    );
    for suffix in ["journal", "new", "old"] {
        assert!(!dir.path().join(format!(".token.{suffix}")).exists());
    }
    let (dir, provider) = fixture(None, false, true);
    assert!(matches!(
        provider.token(true).await,
        Err(AuthError::Cancelled)
    ));
    assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"old");
    for suffix in ["journal", "new", "old"] {
        assert!(!dir.path().join(format!(".token.{suffix}")).exists());
    }
}

#[tokio::test]
async fn revoke_blocks_legacy_and_rejects_mismatched_path() {
    let (dir, mut provider) = fixture(None, false, false);
    provider.path = dir.path().join("different");
    assert!(provider.revoke().await.is_err());
    assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"old");
    provider.path = dir.path().canonicalize().unwrap().join("token");
    provider.revoke().await.unwrap();
    assert!(!dir.path().join("token").exists());
    assert_eq!(
        std::fs::read(dir.path().join(".migration-complete")).unwrap(),
        b"revoked\n"
    );
}
