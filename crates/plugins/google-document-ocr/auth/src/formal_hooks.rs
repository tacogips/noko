//! Feature-gated access to production claim construction.

/// Construct the claims used by the service-account provider.
pub fn claims(
    email: &str,
    now: i64,
) -> Result<noko_google_auth::ServiceAccountClaims, noko_google_auth::error::AuthError> {
    crate::build_claims(email, now)
}

/// Exercise service-account parsing with an isolated transport that is never called.
#[must_use]
pub fn service_account_allowed(raw: &[u8]) -> bool {
    use std::sync::Arc;
    let oauth = noko_google_auth::OAuthClient::new(
        Arc::new(noko_oauth::HttpxOAuthTransport::new()),
        "https://oauth2.googleapis.com/token",
    );
    crate::ServiceAccountProvider::from_json(
        raw,
        oauth,
        Arc::new(noko_clock::SystemClock),
        tokio_util::sync::CancellationToken::new(),
    )
    .is_ok()
}
