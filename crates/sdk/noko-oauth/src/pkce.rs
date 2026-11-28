use crate::{OAuthError, SecretString};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand_core::TryRngCore;

#[derive(Clone, Debug)]
pub struct PkceVerifier(pub SecretString);
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PkceChallenge(pub String);
pub fn generate_pkce<R: TryRngCore + ?Sized>(
    rng: &mut R,
    bytes: usize,
) -> Result<(PkceVerifier, PkceChallenge), OAuthError> {
    if !matches!(bytes, 32 | 48) {
        return Err(OAuthError::InvalidInput("invalid PKCE length".into()));
    }
    let mut raw = vec![0; bytes];
    rng.try_fill_bytes(&mut raw)
        .map_err(|e| OAuthError::Entropy(e.to_string()))?;
    let verifier = SecretString::new(URL_SAFE_NO_PAD.encode(&raw));
    let digest = ring::digest::digest(&ring::digest::SHA256, verifier.expose_secret().as_bytes());
    Ok((
        PkceVerifier(verifier),
        PkceChallenge(URL_SAFE_NO_PAD.encode(digest)),
    ))
}
pub fn generate_pkce_os(bytes: usize) -> Result<(PkceVerifier, PkceChallenge), OAuthError> {
    generate_pkce(&mut rand_core::OsRng, bytes)
}
pub fn generate_state<R: TryRngCore + ?Sized>(rng: &mut R) -> Result<SecretString, OAuthError> {
    let mut raw = [0; 32];
    rng.try_fill_bytes(&mut raw)
        .map_err(|e| OAuthError::Entropy(e.to_string()))?;
    Ok(SecretString::new(URL_SAFE_NO_PAD.encode(raw)))
}
pub fn generate_state_os() -> Result<SecretString, OAuthError> {
    generate_state(&mut rand_core::OsRng)
}
