//! Native OAuth credential revocation.
use std::path::Path;

use noko_google_auth::{
    error::AuthError,
    storage::{FsafePrivateStorage, PrivateStorage, StorageError},
};
use noko_oauth::{HttpTransport, TokenRequest};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::{Zeroize, Zeroizing};

const REVOKE_URI: &str = "https://oauth2.googleapis.com/revoke";

#[derive(Deserialize)]
struct Tokens {
    refresh_token: Option<String>,
    access_token: Option<String>,
}
impl Drop for Tokens {
    fn drop(&mut self) {
        self.refresh_token.zeroize();
        self.access_token.zeroize();
    }
}

/// Revoke the stored OAuth credential once, then persist a revocation sentinel and remove it.
/// Callers must validate the profile and its confirmation and reject external credentials first.
pub async fn revoke_stored_token(
    storage: &FsafePrivateStorage,
    profile_dir: &Path,
    transport: &dyn HttpTransport,
    cancel: CancellationToken,
) -> Result<(), AuthError> {
    let path = profile_dir.join("token.json");
    let guard = storage
        .lock_refresh(&path, cancel.clone())
        .await
        .map_err(|_| {
            if cancel.is_cancelled() {
                AuthError::Cancelled
            } else {
                AuthError::AuthRequired
            }
        })?;
    let raw = Zeroizing::new(guard.read().map_err(|_| AuthError::AuthRequired)?);
    let tokens: Tokens = serde_json::from_slice(&raw).map_err(|_| AuthError::AuthRequired)?;
    let token = tokens
        .refresh_token
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| tokens.access_token.as_deref().filter(|s| !s.is_empty()))
        .ok_or(AuthError::AuthRequired)?;
    let request = TokenRequest {
        url: REVOKE_URI.to_owned(),
        form: vec![("token".to_owned(), token.to_owned())],
        accept_json: false,
    };
    let response = transport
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
    storage
        .write(&profile_dir.join("token.revoked"), b"revoked\n")
        .map_err(|_| AuthError::UnknownOutcome)?;
    match storage.delete(&path) {
        Ok(()) | Err(StorageError::NotFound) => Ok(()),
        Err(_) => Err(AuthError::UnknownOutcome),
    }
}
