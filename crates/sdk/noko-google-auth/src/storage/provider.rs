use super::FsafePrivateStorage;
use crate::{SecretString, env::refresh_due, error::AuthError, http_auth::TokenProvider};
use std::{future::Future, path::PathBuf, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

type FutureResult<'a, T> = Pin<Box<dyn Future<Output = Result<T, AuthError>> + Send + 'a>>;

/// Format and refresh operations for persisted OAuth credentials.
pub trait StoredTokenCodec: Send + Sync {
    /// Decode the access token and its expiry in Unix seconds.
    fn decode(&self, data: &[u8]) -> Result<(SecretString, u64), AuthError>;
    /// Refresh the persisted credential without reopening its path.
    fn refresh<'a>(&'a self, data: Vec<u8>, cancel: CancellationToken)
    -> FutureResult<'a, Vec<u8>>;
}

/// A stored credential provider with pinned refresh locking.
pub struct StoredTokenProvider {
    storage: Arc<FsafePrivateStorage>,
    path: PathBuf,
    codec: Arc<dyn StoredTokenCodec>,
    clock: Arc<dyn noko_clock::Clock>,
    cancel: CancellationToken,
}

impl StoredTokenProvider {
    /// Construct a provider using a credential codec, refresh operation and clock.
    pub fn new(
        storage: Arc<FsafePrivateStorage>,
        path: PathBuf,
        codec: Arc<dyn StoredTokenCodec>,
        clock: Arc<dyn noko_clock::Clock>,
        cancel: CancellationToken,
    ) -> Self {
        Self {
            storage,
            path,
            codec,
            clock,
            cancel,
        }
    }
}

impl TokenProvider for StoredTokenProvider {
    fn token(&self, force_refresh: bool) -> FutureResult<'_, SecretString> {
        Box::pin(async move {
            if self.cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            let guard = self
                .storage
                .lock_refresh(&self.path, self.cancel.clone())
                .await
                .map_err(|_| {
                    if self.cancel.is_cancelled() {
                        AuthError::Cancelled
                    } else {
                        AuthError::AuthRequired
                    }
                })?;
            let data = guard.read().map_err(|_| AuthError::AuthRequired)?;
            let (token, expires) = self.codec.decode(&data)?;
            let now = self.clock.now().timestamp().max(0) as u64;
            if !force_refresh && !refresh_due(now, expires, 60) {
                return Ok(token);
            }
            let updated = tokio::select! {
                result = self.codec.refresh(data, self.cancel.clone()) => result?,
                () = self.cancel.cancelled() => return Err(AuthError::Cancelled),
            };
            let (token, _) = self.codec.decode(&updated)?;
            guard.write(&updated).map_err(|_| AuthError::AuthRequired)?;
            Ok(token)
        })
    }

    fn refreshable(&self) -> bool {
        true
    }
}

/// An externally supplied static token that is never refreshed.
pub struct ExplicitTokenProvider(pub SecretString);
impl TokenProvider for ExplicitTokenProvider {
    fn token(&self, _: bool) -> FutureResult<'_, SecretString> {
        Box::pin(async move { Ok(self.0.clone()) })
    }
    fn refreshable(&self) -> bool {
        false
    }
}

/// Google OAuth credential JSON and refresh-token grant implementation.
pub struct GoogleOAuthTokenCodec {
    client_id: String,
    client_secret: Option<SecretString>,
    transport: Arc<dyn noko_oauth::HttpTransport>,
    clock: Arc<dyn noko_clock::Clock>,
}

impl GoogleOAuthTokenCodec {
    /// Construct a refresh codec with a validated Google client identifier.
    pub fn new(
        client_id: String,
        client_secret: Option<SecretString>,
        transport: Arc<dyn noko_oauth::HttpTransport>,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Result<Self, AuthError> {
        if client_id.is_empty() {
            return Err(AuthError::Config);
        }
        Ok(Self {
            client_id,
            client_secret,
            transport,
            clock,
        })
    }
}

impl StoredTokenCodec for GoogleOAuthTokenCodec {
    fn decode(&self, data: &[u8]) -> Result<(SecretString, u64), AuthError> {
        let value: serde_json::Value =
            serde_json::from_slice(data).map_err(|_| AuthError::AuthRequired)?;
        let token = value
            .get("access_token")
            .and_then(serde_json::Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or(AuthError::AuthRequired)?;
        let expiry = value
            .get("expires_at")
            .and_then(serde_json::Value::as_u64)
            .ok_or(AuthError::AuthRequired)?;
        Ok((SecretString::new(token), expiry))
    }

    fn refresh<'a>(
        &'a self,
        data: Vec<u8>,
        cancel: CancellationToken,
    ) -> FutureResult<'a, Vec<u8>> {
        Box::pin(async move {
            let mut stored: serde_json::Value =
                serde_json::from_slice(&data).map_err(|_| AuthError::AuthRequired)?;
            let refresh = stored
                .get("refresh_token")
                .and_then(serde_json::Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or(AuthError::AuthRequired)?;
            let mut form = vec![
                ("grant_type".to_owned(), "refresh_token".to_owned()),
                ("client_id".to_owned(), self.client_id.clone()),
                ("refresh_token".to_owned(), refresh.to_owned()),
            ];
            if let Some(secret) = &self.client_secret
                && !secret.is_empty()
            {
                form.push((
                    "client_secret".to_owned(),
                    secret.expose_secret().to_owned(),
                ));
            }
            let request = noko_oauth::TokenRequest {
                url: "https://oauth2.googleapis.com/token".to_owned(),
                form,
                accept_json: true,
            };
            let response = self
                .transport
                .post_form(request, cancel.clone())
                .await
                .map_err(|_| {
                    if cancel.is_cancelled() {
                        AuthError::Cancelled
                    } else {
                        AuthError::AuthRequired
                    }
                })?;
            if !(200..300).contains(&response.status) {
                return Err(AuthError::AuthRequired);
            }
            let value: serde_json::Value =
                serde_json::from_slice(&response.body).map_err(|_| AuthError::AuthRequired)?;
            let token = value
                .get("access_token")
                .and_then(serde_json::Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or(AuthError::AuthRequired)?;
            let lifetime = value
                .get("expires_in")
                .and_then(serde_json::Value::as_u64)
                .filter(|v| *v > 0)
                .ok_or(AuthError::AuthRequired)?;
            let now = self.clock.now().timestamp().max(0) as u64;
            let object = stored.as_object_mut().ok_or(AuthError::AuthRequired)?;
            object.insert("access_token".to_owned(), token.into());
            object.insert("expires_at".to_owned(), now.saturating_add(lifetime).into());
            if let Some(rotated) = value
                .get("refresh_token")
                .and_then(serde_json::Value::as_str)
                .filter(|s| !s.is_empty())
            {
                object.insert("refresh_token".to_owned(), rotated.into());
            }
            serde_json::to_vec(&stored).map_err(|_| AuthError::AuthRequired)
        })
    }
}

/// Inputs for resolving explicit, stored and legacy token providers.
pub struct ProviderSelection {
    pub explicit: Option<SecretString>,
    pub stored_path: PathBuf,
    pub legacy_path: PathBuf,
    pub revocation_sentinel: PathBuf,
    pub storage: Arc<FsafePrivateStorage>,
    pub codec: Arc<dyn StoredTokenCodec>,
    pub clock: Arc<dyn noko_clock::Clock>,
    pub cancel: CancellationToken,
}

/// Select the first eligible token source, excluding revoked legacy credentials.
pub async fn select_provider(
    selection: ProviderSelection,
) -> Result<(crate::env::TokenSource, Arc<dyn TokenProvider>), AuthError> {
    use super::PrivateStorage;
    use crate::env::TokenSource;
    if let Some(token) = selection.explicit {
        return Ok((
            TokenSource::Explicit,
            Arc::new(ExplicitTokenProvider(token)),
        ));
    }
    let exists = |path: &std::path::Path| {
        selection
            .storage
            .exists(path)
            .map_err(|_| AuthError::AuthRequired)
    };
    let source = if exists(&selection.stored_path)? {
        TokenSource::Stored
    } else if !exists(&selection.revocation_sentinel)? && exists(&selection.legacy_path)? {
        let guard = selection
            .storage
            .lock_refresh(&selection.stored_path, selection.cancel.clone())
            .await
            .map_err(|_| {
                if selection.cancel.is_cancelled() {
                    AuthError::Cancelled
                } else {
                    AuthError::AuthRequired
                }
            })?;
        match guard.read() {
            Ok(_) => TokenSource::Stored,
            Err(super::StorageError::NotFound) => {
                if exists(&selection.revocation_sentinel)? {
                    return Err(AuthError::AuthRequired);
                }
                let data = selection
                    .storage
                    .read(&selection.legacy_path)
                    .map_err(|_| AuthError::AuthRequired)?;
                selection
                    .storage
                    .write(&selection.revocation_sentinel, b"migrated\n")
                    .map_err(|_| AuthError::AuthRequired)?;
                guard.write(&data).map_err(|_| AuthError::AuthRequired)?;
                TokenSource::Legacy
            }
            Err(_) => return Err(AuthError::AuthRequired),
        }
    } else {
        return Err(AuthError::AuthRequired);
    };
    Ok((
        source,
        Arc::new(StoredTokenProvider::new(
            selection.storage,
            selection.stored_path,
            selection.codec,
            selection.clock,
            selection.cancel,
        )),
    ))
}
