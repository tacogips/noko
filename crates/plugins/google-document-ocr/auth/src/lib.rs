//! Isolated credential selection and service-account authentication for Document AI.
#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod revoke;
pub use revoke::revoke_stored_token;

use std::{future::Future, path::Path, pin::Pin, sync::Arc};

use noko_google_auth::{
    OAuthClient, Rs256Signer, SecretString, ServiceAccountClaims,
    bootstrap::select_google_token_provider,
    env::{self, ExternalSource, ProfileName, TokenSource},
    error::AuthError,
    http_auth::TokenProvider,
    product::GoogleProduct,
    storage::{PrivateStorage, ProviderSelection},
};
use noko_tool_kit::EnvMap;
use serde::Deserialize;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use zeroize::{Zeroize, Zeroizing};

const TOKEN_URI: &str = "https://oauth2.googleapis.com/token";
const SCOPE: &str = "https://www.googleapis.com/auth/cloud-platform";

/// The shared hosted auth bootstrap, which handles login, logout, status and revoke.
pub use noko_google_auth::bootstrap::{Bootstrap as GoogleAuthBootstrap, Preparation};

/// Resolve OCR credential sources without consulting the process environment.
/// Profile-scoped bindings shadow product bindings and conflicts fail closed.
pub async fn select_ocr_provider(
    env: &EnvMap,
    profile: Option<&ProfileName>,
    selection: ProviderSelection,
    oauth: OAuthClient,
) -> Result<(TokenSource, Arc<dyn TokenProvider>), AuthError> {
    let explicit = env::explicit_credential(env, GoogleProduct::Ocr, profile)
        .map_err(|_| AuthError::Config)?;
    match explicit {
        Some((
            kind @ (ExternalSource::ServiceAccountJson | ExternalSource::ServiceAccountPath),
            value,
        )) => {
            let raw = match kind {
                ExternalSource::ServiceAccountJson => Zeroizing::new(value.as_bytes().to_vec()),
                ExternalSource::ServiceAccountPath => Zeroizing::new(
                    selection
                        .storage
                        .read(Path::new(value))
                        .map_err(|_| AuthError::AuthRequired)?,
                ),
                _ => return Err(AuthError::Config),
            };
            if raw.len() > noko_google_auth::storage::MAX_PRIVATE_FILE_BYTES as usize {
                return Err(AuthError::Config);
            }
            let provider =
                ServiceAccountProvider::from_json(&raw, oauth, selection.clock, selection.cancel)?;
            Ok((TokenSource::Explicit, Arc::new(provider)))
        }
        _ => select_google_token_provider(env, GoogleProduct::Ocr, profile, selection).await,
    }
}

#[derive(Deserialize)]
struct ServiceAccount {
    client_email: String,
    private_key: String,
    private_key_id: Option<String>,
    token_uri: Option<String>,
}

struct CachedToken {
    value: SecretString,
    expires_at: i64,
}

/// A service-account token provider that signs in process and caches tokens in memory.
pub struct ServiceAccountProvider {
    signer: Rs256Signer,
    email: String,
    key_id: Option<String>,
    oauth: OAuthClient,
    clock: Arc<dyn noko_clock::Clock>,
    cancel: CancellationToken,
    cached: Mutex<Option<CachedToken>>,
}

impl ServiceAccountProvider {
    /// Parse a service account and immediately discard its private-key text.
    pub fn from_json(
        raw: &[u8],
        oauth: OAuthClient,
        clock: Arc<dyn noko_clock::Clock>,
        cancel: CancellationToken,
    ) -> Result<Self, AuthError> {
        let mut account: ServiceAccount =
            serde_json::from_slice(raw).map_err(|_| AuthError::Config)?;
        if account.client_email.is_empty()
            || account
                .token_uri
                .as_deref()
                .is_some_and(|uri| uri != TOKEN_URI)
        {
            account.private_key.zeroize();
            return Err(AuthError::Config);
        }
        let signer = Rs256Signer::from_pem(&account.private_key).map_err(|_| AuthError::Config);
        account.private_key.zeroize();
        Ok(Self {
            signer: signer?,
            email: account.client_email,
            key_id: account.private_key_id,
            oauth,
            clock,
            cancel,
            cached: Mutex::new(None),
        })
    }

    fn claims(&self, now: i64) -> Result<ServiceAccountClaims, AuthError> {
        build_claims(&self.email, now)
    }
}

fn build_claims(email: &str, now: i64) -> Result<ServiceAccountClaims, AuthError> {
    Ok(ServiceAccountClaims {
        iss: email.to_owned(),
        scope: SCOPE.to_owned(),
        aud: TOKEN_URI.to_owned(),
        iat: now,
        exp: now.checked_add(3600).ok_or(AuthError::Config)?,
        sub: None,
    })
}

impl TokenProvider for ServiceAccountProvider {
    fn token(
        &self,
        force_refresh: bool,
    ) -> Pin<Box<dyn Future<Output = Result<SecretString, AuthError>> + Send + '_>> {
        Box::pin(async move {
            if self.cancel.is_cancelled() {
                return Err(AuthError::Cancelled);
            }
            let mut cached = self.cached.lock().await;
            let now = self.clock.now().timestamp();
            if !force_refresh
                && let Some(token) = cached.as_ref()
                && token.expires_at > now.saturating_add(60)
            {
                return Ok(token.value.clone());
            }
            let assertion = self
                .signer
                .sign_jwt(self.key_id.as_deref(), &self.claims(now)?)
                .map_err(|_| AuthError::Config)?;
            let response = self
                .oauth
                .exchange_jwt_assertion(&assertion, self.cancel.clone())
                .await
                .map_err(|_| {
                    if self.cancel.is_cancelled() {
                        AuthError::Cancelled
                    } else {
                        AuthError::AuthRequired
                    }
                })?;
            let lifetime = response
                .expires_in
                .and_then(|v| i64::try_from(v).ok())
                .filter(|v| *v > 0)
                .ok_or(AuthError::AuthRequired)?;
            if response.access_token.expose_secret().is_empty() {
                return Err(AuthError::AuthRequired);
            }
            let expiry = now.checked_add(lifetime).ok_or(AuthError::AuthRequired)?;
            let value = response.access_token;
            *cached = Some(CachedToken {
                value: value.clone(),
                expires_at: expiry,
            });
            Ok(value)
        })
    }
    fn refreshable(&self) -> bool {
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_google_auth::env::{EnvError, EnvGroup};

    #[test]
    fn explicit_profile_shadows_and_conflicts_fail_closed() {
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_GOOGLE_DOCUMENT_OCR_SERVICE_ACCOUNT_JSON".into(),
            "product".into(),
        );
        env.insert(
            "NOKO_GOOGLE_DOCUMENT_OCR_CREDENTIAL_TEAM_ACCESS_TOKEN".into(),
            "profile".into(),
        );
        let profile = ProfileName::parse("team").unwrap();
        let (source, value) = env::explicit_credential(&env, GoogleProduct::Ocr, Some(&profile))
            .unwrap()
            .unwrap();
        assert_eq!(source, ExternalSource::AccessToken);
        assert_eq!(value, "profile");
        env.insert(
            "NOKO_GOOGLE_DOCUMENT_OCR_CREDENTIAL_TEAM_TOKEN_STORE_JSON".into(),
            "other".into(),
        );
        assert!(matches!(
            env::explicit_credential(&env, GoogleProduct::Ocr, Some(&profile)),
            Err(EnvError::Conflict)
        ));
        assert!(
            env::select_external(
                EnvGroup::default(),
                EnvGroup {
                    access_token: true,
                    service_account_path: true,
                    ..EnvGroup::default()
                }
            )
            .is_err()
        );
    }

    #[test]
    fn invalid_service_account_never_accepts_untrusted_token_uri() {
        let raw = br#"{"client_email":"x","private_key":"x","token_uri":"https://invalid.example/token"}"#;
        let result = ServiceAccountProvider::from_json(
            raw,
            OAuthClient::default(),
            Arc::new(noko_clock::SystemClock),
            CancellationToken::new(),
        );
        assert!(matches!(result, Err(AuthError::Config)));
    }
}
