//! Credential refresh without discarding structured Google OAuth errors.
use std::{path::PathBuf, sync::Arc};

use noko_google_auth::{
    OAuthClient, OAuthClientError, OAuthErrorDetail, Rs256Signer, SecretString,
    ServiceAccountClaims,
    env::{self, ExternalSource, ProfileName, refresh_due},
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage},
};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

/// Failure to acquire an access token. Credential contents are never displayed.
#[derive(Debug, thiserror::Error)]
pub enum ServiceError {
    #[error("reauthentication required")]
    AuthRequired(OAuthErrorDetail),
    #[error("invalid credential")]
    InvalidCredential,
    #[error("credential storage unavailable")]
    Storage,
    #[error("token request failed")]
    OAuth,
}

impl ServiceError {
    /// Structured reauthentication fields suitable for a command error envelope.
    #[must_use]
    pub fn envelope_detail(&self) -> Option<serde_json::Value> {
        let Self::AuthRequired(detail) = self else {
            return None;
        };
        Some(serde_json::json!({
            "oauthError": detail.oauth_error,
            "oauthErrorSubtype": detail.oauth_error_subtype,
            "reauthenticationRequired": detail.reauthentication_required,
            "automaticRetry": detail.automatic_retry,
        }))
    }
}

enum Source {
    Static(SecretString),
    External(Mutex<Vec<u8>>),
    Persisted {
        storage: Arc<FsafePrivateStorage>,
        path: PathBuf,
    },
    ServiceAccount {
        signer: Box<Rs256Signer>,
        email: String,
        key_id: Option<String>,
        scope: String,
        cached: Mutex<Option<(SecretString, u64)>>,
    },
}

/// Locations and OAuth settings supplied by the composing application.
pub struct CredentialSelection {
    pub storage: Arc<FsafePrivateStorage>,
    pub canonical: PathBuf,
    pub legacy: PathBuf,
    pub revoked: bool,
    pub client_id: String,
    pub client_secret: SecretString,
    pub scope: String,
    pub oauth: OAuthClient,
}

/// Token provider with a single direct OAuth refresh attempt per request.
pub struct ServiceCredentialProvider {
    source: Source,
    client_id: String,
    client_secret: SecretString,
    oauth: OAuthClient,
}

impl ServiceCredentialProvider {
    /// Resolve explicit service credentials before a canonical or unrevoked legacy token.
    pub fn select(
        environment: &noko_tool_kit::EnvMap,
        profile: Option<&ProfileName>,
        selection: CredentialSelection,
    ) -> Result<Self, ServiceError> {
        let explicit = env::explicit_credential(environment, GoogleProduct::Service, profile)
            .map_err(|_| ServiceError::InvalidCredential)?;
        if let Some((kind, value)) = explicit {
            return match kind {
                ExternalSource::AccessToken => Ok(Self::access_token(SecretString::new(value))),
                ExternalSource::TokenStoreJson => Self::external(
                    value.as_bytes().to_vec(),
                    selection.client_id,
                    selection.client_secret,
                    selection.oauth,
                ),
                ExternalSource::TokenStorePath => {
                    let data = selection
                        .storage
                        .read(std::path::Path::new(value))
                        .map_err(|_| ServiceError::Storage)?;
                    Self::external(
                        data,
                        selection.client_id,
                        selection.client_secret,
                        selection.oauth,
                    )
                }
                ExternalSource::ServiceAccountJson => {
                    Self::service_account(value.as_bytes(), selection.scope, selection.oauth)
                }
                ExternalSource::ServiceAccountPath => {
                    let data = selection
                        .storage
                        .read(std::path::Path::new(value))
                        .map_err(|_| ServiceError::Storage)?;
                    Self::service_account(&data, selection.scope, selection.oauth)
                }
            };
        }
        let path = env::select_xdg_location(
            &selection.canonical,
            &selection.legacy,
            selection.revoked,
            |path| selection.storage.exists(path),
        )
        .map_err(|_| ServiceError::Storage)?
        .ok_or(ServiceError::InvalidCredential)?;
        Ok(Self::persisted(
            selection.storage,
            path,
            selection.client_id,
            selection.client_secret,
            selection.oauth,
        ))
    }

    /// Parse and retain an in-process signer for a service-account credential.
    pub fn service_account(
        data: &[u8],
        scope: String,
        oauth: OAuthClient,
    ) -> Result<Self, ServiceError> {
        if data.len() as u64 > noko_google_auth::storage::MAX_PRIVATE_FILE_BYTES || scope.is_empty()
        {
            return Err(ServiceError::InvalidCredential);
        }
        let document: serde_json::Value =
            serde_json::from_slice(data).map_err(|_| ServiceError::InvalidCredential)?;
        let signer = Rs256Signer::from_pem(field(&document, "private_key")?)
            .map_err(|_| ServiceError::InvalidCredential)?;
        let email = field(&document, "client_email")?.to_owned();
        let key_id = document
            .get("private_key_id")
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned);
        Ok(Self {
            source: Source::ServiceAccount {
                signer: Box::new(signer),
                email,
                key_id,
                scope,
                cached: Mutex::new(None),
            },
            client_id: String::new(),
            client_secret: SecretString::new(""),
            oauth,
        })
    }

    /// Construct an external token store that never writes its refreshed data to disk.
    pub fn external(
        data: Vec<u8>,
        client_id: String,
        client_secret: SecretString,
        oauth: OAuthClient,
    ) -> Result<Self, ServiceError> {
        let document = decode(&data)?;
        let source = if field(&document, "refresh_token").is_ok() {
            Source::External(Mutex::new(data))
        } else {
            Source::Static(SecretString::new(field(&document, "access_token")?))
        };
        Ok(Self {
            source,
            client_id,
            client_secret,
            oauth,
        })
    }

    /// Construct a stored token provider; each refresh holds the descriptor-pinned lock.
    #[must_use]
    pub fn persisted(
        storage: Arc<FsafePrivateStorage>,
        path: PathBuf,
        client_id: String,
        client_secret: SecretString,
        oauth: OAuthClient,
    ) -> Self {
        Self {
            source: Source::Persisted { storage, path },
            client_id,
            client_secret,
            oauth,
        }
    }

    /// Construct a non-refreshable explicit access-token provider.
    #[must_use]
    pub fn access_token(token: SecretString) -> Self {
        Self {
            source: Source::Static(token),
            client_id: String::new(),
            client_secret: SecretString::new(String::new()),
            oauth: OAuthClient::default(),
        }
    }

    /// Return the current token, refreshing when needed with a 60-second margin.
    pub async fn token(
        &self,
        force_refresh: bool,
        now: u64,
        cancel: CancellationToken,
    ) -> Result<SecretString, ServiceError> {
        match &self.source {
            Source::Static(token) => {
                if force_refresh || token.is_empty() {
                    Err(ServiceError::InvalidCredential)
                } else {
                    Ok(token.clone())
                }
            }
            Source::External(data) => {
                let mut guard = tokio::select! {
                    () = cancel.cancelled() => return Err(ServiceError::OAuth),
                    guard = data.lock() => guard,
                };
                let (token, updated) = self
                    .refresh_if_needed(&guard, force_refresh, now, cancel)
                    .await?;
                if let Some(updated) = updated {
                    *guard = updated;
                }
                Ok(token)
            }
            Source::Persisted { storage, path } => {
                let guard = storage
                    .lock_refresh(path, cancel.clone())
                    .await
                    .map_err(|_| ServiceError::Storage)?;
                let data = guard.read().map_err(|_| ServiceError::Storage)?;
                let (token, updated) = self
                    .refresh_if_needed(&data, force_refresh, now, cancel)
                    .await?;
                if let Some(updated) = updated {
                    guard.write(&updated).map_err(|_| ServiceError::Storage)?;
                }
                Ok(token)
            }
            Source::ServiceAccount {
                signer,
                email,
                key_id,
                scope,
                cached,
            } => {
                let mut guard = tokio::select! {
                    () = cancel.cancelled() => return Err(ServiceError::OAuth),
                    guard = cached.lock() => guard,
                };
                if !force_refresh
                    && let Some((token, expires)) = guard.as_ref()
                    && !refresh_due(now, *expires, 60)
                {
                    return Ok(token.clone());
                }
                let iat = i64::try_from(now).map_err(|_| ServiceError::InvalidCredential)?;
                let exp = iat
                    .checked_add(3600)
                    .ok_or(ServiceError::InvalidCredential)?;
                let claims = ServiceAccountClaims {
                    iss: email.clone(),
                    scope: scope.clone(),
                    aud: "https://oauth2.googleapis.com/token".to_owned(),
                    iat,
                    exp,
                    sub: None,
                };
                let assertion = signer
                    .sign_jwt(key_id.as_deref(), &claims)
                    .map_err(|_| ServiceError::InvalidCredential)?;
                let response = self
                    .oauth
                    .exchange_jwt_assertion(&assertion, cancel)
                    .await
                    .map_err(|_| ServiceError::OAuth)?;
                let lifetime = response
                    .expires_in
                    .filter(|v| *v > 0)
                    .ok_or(ServiceError::InvalidCredential)?;
                if response.access_token.is_empty() {
                    return Err(ServiceError::InvalidCredential);
                }
                let token = response.access_token;
                *guard = Some((token.clone(), now.saturating_add(lifetime)));
                Ok(token)
            }
        }
    }

    async fn refresh_if_needed(
        &self,
        data: &[u8],
        force: bool,
        now: u64,
        cancel: CancellationToken,
    ) -> Result<(SecretString, Option<Vec<u8>>), ServiceError> {
        let mut document = decode(data)?;
        let access = field(&document, "access_token")?;
        let expires = document
            .get("expires_at")
            .and_then(serde_json::Value::as_u64)
            .unwrap_or(0);
        if !force && !refresh_due(now, expires, 60) {
            return Ok((SecretString::new(access.to_owned()), None));
        }
        let refresh = SecretString::new(field(&document, "refresh_token")?.to_owned());
        if self.client_id.is_empty() {
            return Err(ServiceError::InvalidCredential);
        }
        let response = self
            .oauth
            .refresh_token(&self.client_id, &self.client_secret, &refresh, cancel)
            .await
            .map_err(|err| match err {
                OAuthClientError::ReauthRequired(detail) => ServiceError::AuthRequired(detail),
                _ => ServiceError::OAuth,
            })?;
        let lifetime = response
            .expires_in
            .filter(|v| *v > 0)
            .ok_or(ServiceError::InvalidCredential)?;
        if response.access_token.is_empty() {
            return Err(ServiceError::InvalidCredential);
        }
        let object = document
            .as_object_mut()
            .ok_or(ServiceError::InvalidCredential)?;
        object.insert(
            "access_token".into(),
            response.access_token.expose_secret().into(),
        );
        object.insert("expires_at".into(), now.saturating_add(lifetime).into());
        if let Some(rotated) = response.refresh_token.filter(|v| !v.is_empty()) {
            object.insert("refresh_token".into(), rotated.expose_secret().into());
        }
        let bytes = serde_json::to_vec(&document).map_err(|_| ServiceError::InvalidCredential)?;
        Ok((response.access_token, Some(bytes)))
    }
}

fn decode(data: &[u8]) -> Result<serde_json::Value, ServiceError> {
    if data.len() as u64 > noko_google_auth::storage::MAX_PRIVATE_FILE_BYTES {
        return Err(ServiceError::InvalidCredential);
    }
    let value: serde_json::Value =
        serde_json::from_slice(data).map_err(|_| ServiceError::InvalidCredential)?;
    field(&value, "access_token")?;
    Ok(value)
}

fn field<'a>(value: &'a serde_json::Value, name: &str) -> Result<&'a str, ServiceError> {
    value
        .get(name)
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or(ServiceError::InvalidCredential)
}
