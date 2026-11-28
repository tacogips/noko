use noko_google_auth::storage::{FsafePrivateStorage, PrivateStorage, StorageError};
use noko_oauth::{HttpTransport, OAuthError, TokenRequest, TokenResponse};
use noko_plugin_gocr_auth::revoke_stored_token;
use std::{future::Future, pin::Pin, sync::Mutex};
use tokio_util::sync::CancellationToken;

struct Transport {
    status: u16,
    requests: Mutex<Vec<TokenRequest>>,
}
impl HttpTransport for Transport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        self.requests.lock().unwrap().push(request);
        Box::pin(async move {
            Ok(TokenResponse {
                status: self.status,
                body: Vec::new(),
            })
        })
    }
}

#[tokio::test]
async fn stored_revocation_is_single_attempt_and_fail_closed() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("profile");
    let path = dir.join("token.json");
    let storage = FsafePrivateStorage::default();
    let data = br#"{"access_token":"access","refresh_token":"refresh"}"#;
    storage.write(&path, data).unwrap();
    let failed = Transport {
        status: 503,
        requests: Mutex::new(Vec::new()),
    };
    assert!(
        revoke_stored_token(&storage, &dir, &failed, CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(storage.read(&path).unwrap(), data);
    assert!(matches!(
        storage.read(&dir.join("token.revoked")),
        Err(StorageError::NotFound)
    ));
    let successful = Transport {
        status: 200,
        requests: Mutex::new(Vec::new()),
    };
    revoke_stored_token(&storage, &dir, &successful, CancellationToken::new())
        .await
        .unwrap();
    let requests = successful.requests.lock().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].url, "https://oauth2.googleapis.com/revoke");
    assert_eq!(
        requests[0].form,
        [("token".to_owned(), "refresh".to_owned())]
    );
    assert_eq!(failed.requests.lock().unwrap().len(), 1);
    assert!(matches!(storage.read(&path), Err(StorageError::NotFound)));
    assert_eq!(
        storage.read(&dir.join("token.revoked")).unwrap(),
        b"revoked\n"
    );
}
