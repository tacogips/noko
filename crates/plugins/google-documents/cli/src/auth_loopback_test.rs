//! Loopback-only transport for explicitly enabled integration builds.
use super::*;
use noko_google_auth::{
    bootstrap::select_google_token_provider,
    client_config::OAuthClientConfig,
    storage::{GoogleOAuthTokenCodec, ProviderSelection},
};
use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, TokenRequest, TokenResponse};
use std::{future::Future, pin::Pin};

struct LoopbackTransport(String);
impl HttpTransport for LoopbackTransport {
    fn post_form<'a>(
        &'a self,
        mut request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        request.url = format!("{}/token", self.0);
        Box::pin(async move { HttpxOAuthTransport::new().post_form(request, cancel).await })
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn token(
    env: &EnvMap,
    product: DocProduct,
    profile: Option<&ProfileName>,
    paths: GoogleTokenPaths,
    client: &OAuthClientConfig,
    storage: Arc<FsafePrivateStorage>,
    cancel: CancellationToken,
    endpoint: &str,
    force: bool,
) -> Result<SecretString, ()> {
    if !crate::is_test_loopback(endpoint) {
        return Err(());
    }
    let (id, secret) = match client {
        OAuthClientConfig::Installed { client_id, .. } => (client_id.clone(), None),
        OAuthClientConfig::Web {
            client_id,
            client_secret,
            ..
        } => (client_id.clone(), Some(client_secret.clone())),
    };
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let codec = GoogleOAuthTokenCodec::new(
        id,
        secret,
        Arc::new(LoopbackTransport(endpoint.to_owned())),
        clock.clone(),
    )
    .map_err(|_| ())?;
    let (_, provider) = select_google_token_provider(
        env,
        google_product(product),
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
    .map_err(|_| ())?;
    provider.token(force).await.map_err(|_| ())
}
