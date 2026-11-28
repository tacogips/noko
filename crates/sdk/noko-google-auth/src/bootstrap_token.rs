//! Token provider selection for an isolated product and profile.
use crate::{
    SecretString,
    env::{self, ProfileName, TokenSource},
    error::AuthError,
    http_auth::TokenProvider,
    product::GoogleProduct,
    storage::{ProviderSelection, select_provider},
};
use std::sync::Arc;

/// Resolve an explicit product/profile access token and otherwise use the stored or unrevoked legacy token.
/// Other external credential types fail closed until their provider is available.
pub async fn select_google_token_provider(
    env: &noko_tool_kit::EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
    mut selection: ProviderSelection,
) -> Result<(TokenSource, Arc<dyn TokenProvider>), AuthError> {
    use crate::storage::PrivateStorage;
    selection.explicit =
        match env::explicit_credential(env, product, profile).map_err(|_| AuthError::Config)? {
            None => None,
            Some((env::ExternalSource::AccessToken, token)) => Some(SecretString::new(token)),
            Some((
                kind @ (env::ExternalSource::TokenStoreJson | env::ExternalSource::TokenStorePath),
                value,
            )) => {
                let data = match kind {
                    env::ExternalSource::TokenStoreJson => value.as_bytes().to_vec(),
                    env::ExternalSource::TokenStorePath => selection
                        .storage
                        .read(std::path::Path::new(value))
                        .map_err(|_| AuthError::AuthRequired)?,
                    _ => return Err(AuthError::Config),
                };
                if data.len() > crate::storage::MAX_PRIVATE_FILE_BYTES as usize {
                    return Err(AuthError::Config);
                }
                let document: serde_json::Value =
                    serde_json::from_slice(&data).map_err(|_| AuthError::Config)?;
                if document
                    .get("refresh_token")
                    .and_then(serde_json::Value::as_str)
                    .is_some_and(|v| !v.is_empty())
                {
                    selection.codec.decode(&data)?;
                    return Ok((
                        TokenSource::Explicit,
                        Arc::new(ExternalTokenProvider {
                            data: tokio::sync::Mutex::new(data),
                            codec: selection.codec,
                            clock: selection.clock,
                            cancel: selection.cancel,
                        }),
                    ));
                }
                let token = document
                    .get("access_token")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    .ok_or(AuthError::AuthRequired)?;
                Some(SecretString::new(token))
            }
            Some(_) => return Err(AuthError::Config),
        };
    select_provider(selection).await
}

/// Explicit credential locations supplied by the composing application.
pub struct GoogleTokenPaths {
    pub stored: std::path::PathBuf,
    pub legacy: std::path::PathBuf,
    pub revocation_sentinel: std::path::PathBuf,
}

/// Construct a production refresh codec and select the configured token source.
pub async fn production_token_provider(
    env: &noko_tool_kit::EnvMap,
    product: GoogleProduct,
    profile: Option<&ProfileName>,
    paths: GoogleTokenPaths,
    client: &crate::client_config::OAuthClientConfig,
    storage: Arc<crate::storage::FsafePrivateStorage>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<(TokenSource, Arc<dyn TokenProvider>), AuthError> {
    use crate::client_config::OAuthClientConfig;
    let (client_id, secret) = match client {
        OAuthClientConfig::Installed { client_id, .. } => (client_id.clone(), None),
        OAuthClientConfig::Web {
            client_id,
            client_secret,
            ..
        } => (client_id.clone(), Some(client_secret.clone())),
    };
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let codec = crate::storage::GoogleOAuthTokenCodec::new(
        client_id,
        secret,
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        clock.clone(),
    )?;
    select_google_token_provider(
        env,
        product,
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
    )
    .await
}

/// Refreshable external credentials stay in memory and are never written back.
struct ExternalTokenProvider {
    data: tokio::sync::Mutex<Vec<u8>>,
    codec: Arc<dyn crate::storage::StoredTokenCodec>,
    clock: Arc<dyn noko_clock::Clock>,
    cancel: tokio_util::sync::CancellationToken,
}
impl TokenProvider for ExternalTokenProvider {
    fn token(
        &self,
        force_refresh: bool,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<SecretString, AuthError>> + Send + '_>,
    > {
        Box::pin(async move {
            if self.cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            let mut data = tokio::select! { () = self.cancel.cancelled() => return Err(AuthError::Cancelled), guard = self.data.lock() => guard };
            let (token, expiry) = self.codec.decode(&data)?;
            let now = self.clock.now().timestamp().max(0) as u64;
            if !force_refresh && !env::refresh_due(now, expiry, 60) {
                return Ok(token);
            }
            let updated = tokio::select! { () = self.cancel.cancelled() => return Err(AuthError::Cancelled), result = self.codec.refresh(data.clone(), self.cancel.clone()) => result? };
            let (token, _) = self.codec.decode(&updated)?;
            *data = updated;
            Ok(token)
        })
    }
    fn refreshable(&self) -> bool {
        true
    }
}
