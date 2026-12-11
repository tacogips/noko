//! Gmail credential refresh and revocation through the crash-recoverable store.
//!
//! Acquire the SDK refresh lock before any TokenStore operation. Login and SDK
//! refresh use that same lock, so they cannot interleave with journal recovery
//! or mutation. The store must refer to the same credential as `path`.
use std::{future::Future, path::PathBuf, pin::Pin, sync::Arc};

use noko_google_auth::{
    SecretString,
    env::{ProfileName, TokenSource, refresh_due},
    error::AuthError,
    http_auth::TokenProvider,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage, ProviderSelection, StoredTokenCodec},
};
use tokio_util::sync::CancellationToken;

use crate::token_store::TokenStore;

/// A journaled provider. The SDK lock is always acquired before the store lock.
pub struct JournaledTokenProvider {
    store: Arc<TokenStore>,
    storage: Arc<FsafePrivateStorage>,
    path: PathBuf,
    revocation_sentinel: PathBuf,
    codec: Arc<dyn StoredTokenCodec>,
    clock: Arc<dyn noko_clock::Clock>,
    cancel: CancellationToken,
}

impl JournaledTokenProvider {
    /// Build a provider for a store and SDK storage pointing at the same token.
    pub fn new(
        store: Arc<TokenStore>,
        storage: Arc<FsafePrivateStorage>,
        path: PathBuf,
        revocation_sentinel: PathBuf,
        codec: Arc<dyn StoredTokenCodec>,
        clock: Arc<dyn noko_clock::Clock>,
        cancel: CancellationToken,
    ) -> Self {
        Self {
            store,
            storage,
            path,
            revocation_sentinel,
            codec,
            clock,
            cancel,
        }
    }

    /// Revoke the currently stored credential while holding both writer locks.
    pub async fn revoke(&self) -> Result<(), AuthError> {
        if self.cancel.is_cancelled() {
            return Err(AuthError::Cancelled);
        }
        let _guard = self
            .storage
            .lock_refresh_with_recovery(&self.path, self.cancel.clone(), || self.recover_locked())
            .await
            .map_err(|_| self.lock_error())?;
        self.check_path()?;
        let (_, identity) = self.store.read().map_err(|_| AuthError::AuthRequired)?;
        if self.cancel.is_cancelled() {
            return Err(AuthError::Cancelled);
        }
        self.storage
            .write(&self.revocation_sentinel, b"revoked\n")
            .map_err(|_| AuthError::AuthRequired)?;
        self.store
            .mutate(identity, None)
            .map_err(|_| AuthError::AuthRequired)
    }

    fn check_path(&self) -> Result<(), AuthError> {
        if self
            .store
            .matches_path(&self.path)
            .map_err(|_| AuthError::AuthRequired)?
        {
            Ok(())
        } else {
            Err(AuthError::AuthRequired)
        }
    }

    fn recover_locked(&self) -> Result<(), noko_google_auth::storage::StorageError> {
        self.check_path()
            .map_err(|_| noko_google_auth::storage::StorageError::RecoveryRequired)?;
        self.store
            .recover()
            .map_err(|_| noko_google_auth::storage::StorageError::RecoveryRequired)
    }

    fn lock_error(&self) -> AuthError {
        if self.cancel.is_cancelled() {
            AuthError::Cancelled
        } else {
            AuthError::AuthRequired
        }
    }
}

impl TokenProvider for JournaledTokenProvider {
    fn token(
        &self,
        force_refresh: bool,
    ) -> Pin<Box<dyn Future<Output = Result<SecretString, AuthError>> + Send + '_>> {
        Box::pin(async move {
            if self.cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            let _guard = self
                .storage
                .lock_refresh_with_recovery(&self.path, self.cancel.clone(), || {
                    self.recover_locked()
                })
                .await
                .map_err(|_| self.lock_error())?;
            self.check_path()?;
            let (data, identity) = self.store.read().map_err(|_| AuthError::AuthRequired)?;
            let (token, expiry) = self.codec.decode(&data)?;
            let now = self.clock.now().timestamp().max(0) as u64;
            if !force_refresh && !refresh_due(now, expiry, 60) {
                return Ok(token);
            }
            let updated = tokio::select! { biased; () = self.cancel.cancelled() => return Err(AuthError::Cancelled), result = self.codec.refresh(data, self.cancel.clone()) => result? };
            let (token, _) = self.codec.decode(&updated)?;
            if self.cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            self.store
                .mutate(identity, Some(&updated))
                .map_err(|_| AuthError::AuthRequired)?;
            Ok(token)
        })
    }
    fn refreshable(&self) -> bool {
        true
    }
}

/// Select an explicit or stored Gmail credential, using the journal for stored credentials.
/// The caller supplies a store for `selection.stored_path`.
pub async fn select_journaled_provider(
    env: &noko_tool_kit::EnvMap,
    profile: Option<&ProfileName>,
    selection: ProviderSelection,
    store: Arc<TokenStore>,
) -> Result<(TokenSource, Arc<dyn TokenProvider>), AuthError> {
    if noko_google_auth::env::explicit_credential(env, GoogleProduct::Gmail, profile)
        .map_err(|_| AuthError::Config)?
        .is_some()
    {
        return noko_google_auth::bootstrap::select_google_token_provider(
            env,
            GoogleProduct::Gmail,
            profile,
            selection,
        )
        .await;
    }
    let provider = Arc::new(JournaledTokenProvider::new(
        store,
        selection.storage.clone(),
        selection.stored_path.clone(),
        selection.revocation_sentinel.clone(),
        selection.codec.clone(),
        selection.clock.clone(),
        selection.cancel.clone(),
    ));
    {
        let _guard = provider
            .storage
            .lock_refresh_with_recovery(&provider.path, provider.cancel.clone(), || {
                provider.recover_locked()
            })
            .await
            .map_err(|_| provider.lock_error())?;
        provider.check_path()?;
        provider
            .store
            .recover()
            .map_err(|_| AuthError::AuthRequired)?;
    }
    let (source, selected) = noko_google_auth::bootstrap::select_google_token_provider(
        env,
        GoogleProduct::Gmail,
        profile,
        selection,
    )
    .await?;
    match source {
        TokenSource::Stored | TokenSource::Legacy => Ok((source, provider)),
        _ => Ok((source, selected)),
    }
}

/// Construct the production Google codec and select a journaled Gmail provider.
#[allow(clippy::too_many_arguments)]
pub async fn production_journaled_provider(
    env: &noko_tool_kit::EnvMap,
    profile: Option<&ProfileName>,
    paths: noko_google_auth::bootstrap::GoogleTokenPaths,
    client: &noko_google_auth::client_config::OAuthClientConfig,
    storage: Arc<FsafePrivateStorage>,
    store: Arc<TokenStore>,
    cancel: CancellationToken,
) -> Result<(TokenSource, Arc<dyn TokenProvider>), AuthError> {
    use noko_google_auth::client_config::OAuthClientConfig;
    let (client_id, secret) = match client {
        OAuthClientConfig::Installed { client_id, .. } => (client_id.clone(), None),
        OAuthClientConfig::Web {
            client_id,
            client_secret,
            ..
        } => (client_id.clone(), Some(client_secret.clone())),
    };
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let codec = noko_google_auth::storage::GoogleOAuthTokenCodec::new(
        client_id,
        secret,
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        clock.clone(),
    )?;
    select_journaled_provider(
        env,
        profile,
        ProviderSelection {
            explicit: None,
            stored_path: paths.stored,
            legacy_path: paths.legacy,
            revocation_sentinel: paths.revocation_sentinel,
            storage,
            codec: Arc::new(codec),
            clock,
            cancel,
        },
        store,
    )
    .await
}

#[cfg(test)]
#[path = "token_provider_tests.rs"]
mod tests;
