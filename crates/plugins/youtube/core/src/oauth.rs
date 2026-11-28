//! OAuth authorization and refresh building blocks.
use noko_oauth::{HttpTransport, PkceVerifier, SecretString, TokenRequest, TokenResponse};
use tokio_util::sync::CancellationToken;

/// Sensitive authorization state, retained until the loopback callback.
pub struct Authorization {
    pub url: url::Url,
    pub state: SecretString,
    pub verifier: PkceVerifier,
}

/// Create a PKCE S256 request for a loopback redirect.
pub fn authorization(
    client_id: &str,
    redirect: &str,
    scope: crate::YouTubeScope,
) -> Result<Authorization, noko_oauth::OAuthError> {
    let uri = url::Url::parse(redirect)
        .map_err(|_| noko_oauth::OAuthError::InvalidInput("invalid redirect".into()))?;
    if uri.scheme() != "http"
        || !matches!(uri.host_str(), Some("127.0.0.1" | "[::1]"))
        || !uri.username().is_empty()
        || uri.password().is_some()
    {
        return Err(noko_oauth::OAuthError::InvalidInput(
            "redirect must use loopback HTTP".into(),
        ));
    }
    if client_id.is_empty() {
        return Err(noko_oauth::OAuthError::InvalidInput(
            "client ID is required".into(),
        ));
    }
    let (verifier, challenge) = noko_oauth::generate_pkce_os(32)?;
    let state = noko_oauth::generate_state_os()?;
    let mut url =
        url::Url::parse("https://accounts.google.com/o/oauth2/v2/auth").map_err(|_| {
            noko_oauth::OAuthError::InvalidInput("invalid authorization endpoint".into())
        })?;
    let scope = match scope {
        crate::YouTubeScope::Readonly => "https://www.googleapis.com/auth/youtube.readonly",
        crate::YouTubeScope::ForceSsl => "https://www.googleapis.com/auth/youtube.force-ssl",
    };
    url.query_pairs_mut()
        .append_pair("client_id", client_id)
        .append_pair("redirect_uri", redirect)
        .append_pair("response_type", "code")
        .append_pair("scope", scope)
        .append_pair("access_type", "offline")
        .append_pair("state", state.expose_secret())
        .append_pair("code_challenge", &challenge.0)
        .append_pair("code_challenge_method", "S256");
    Ok(Authorization {
        url,
        state,
        verifier,
    })
}

/// Exchange a refresh token exactly once against the fixed Google endpoint.
pub async fn refresh(
    transport: &dyn HttpTransport,
    client_id: &str,
    client_secret: &str,
    refresh_token: &str,
    cancel: CancellationToken,
) -> Result<TokenResponse, noko_oauth::OAuthError> {
    if client_id.is_empty() || refresh_token.is_empty() {
        return Err(noko_oauth::OAuthError::InvalidInput(
            "credentials are incomplete".into(),
        ));
    }
    let mut form = vec![
        ("grant_type".into(), "refresh_token".into()),
        ("client_id".into(), client_id.into()),
        ("refresh_token".into(), refresh_token.into()),
    ];
    if !client_secret.is_empty() {
        form.push(("client_secret".into(), client_secret.into()));
    }
    transport
        .post_form(
            TokenRequest {
                url: "https://oauth2.googleapis.com/token".into(),
                form,
                accept_json: true,
            },
            cancel,
        )
        .await
}

/// Dependencies and configuration for an interactive loopback login.
pub struct Login<'a> {
    pub client_id: &'a str,
    pub client_secret: &'a str,
    pub scope: crate::YouTubeScope,
    pub browser: &'a dyn noko_oauth::BrowserOpener,
    pub transport: &'a dyn HttpTransport,
    pub clock: &'a dyn noko_clock::Clock,
    pub env: &'a noko_tool_kit::EnvMap,
    pub progress: &'a mut dyn noko_tool_kit::ProgressWriter,
    pub no_open: bool,
    pub timeout: std::time::Duration,
}

/// Run one authorization-code exchange using a loopback listener and PKCE S256.
pub async fn login(
    settings: Login<'_>,
    cancel: CancellationToken,
) -> Result<TokenResponse, noko_oauth::OAuthError> {
    let listener = noko_oauth::LoopbackListener::bind(noko_oauth::LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 16 * 1024,
    })
    .await?;
    let redirect = format!(
        "http://127.0.0.1:{}/callback",
        listener.local_addr()?.port()
    );
    let auth = authorization(settings.client_id, &redirect, settings.scope)?;
    settings
        .browser
        .present(
            auth.url.as_str(),
            settings.env,
            settings.no_open,
            settings.progress,
            cancel.clone(),
        )
        .await?;
    let (conn, callback) = listener
        .accept_once(settings.clock, settings.timeout, cancel.clone())
        .await?;
    let callback =
        callback.map_err(|_| noko_oauth::OAuthError::InvalidInput("invalid callback".into()))?;
    let values = |key: &str| {
        callback
            .query
            .iter()
            .filter(|entry| entry.key == key)
            .filter_map(|entry| entry.value.as_deref())
            .collect::<Vec<_>>()
    };
    let states = values("state");
    let codes = values("code");
    if callback.target.split('?').next() != Some("/callback")
        || states.len() != 1
        || codes.len() != 1
        || callback
            .query
            .iter()
            .filter(|entry| entry.key == "state")
            .count()
            != 1
        || callback
            .query
            .iter()
            .filter(|entry| entry.key == "code")
            .count()
            != 1
        || codes[0].is_empty()
        || states[0] != auth.state.expose_secret()
    {
        let _ = conn
            .respond(400, "text/plain", "Authorization failed.")
            .await;
        return Err(noko_oauth::OAuthError::InvalidInput(
            "invalid authorization callback".into(),
        ));
    }
    conn.respond(
        200,
        "text/plain",
        "Authorization received. You may close this window.",
    )
    .await?;
    let mut form = vec![
        ("grant_type".into(), "authorization_code".into()),
        ("client_id".into(), settings.client_id.into()),
        ("code".into(), codes[0].into()),
        ("redirect_uri".into(), redirect),
        (
            "code_verifier".into(),
            auth.verifier.0.expose_secret().into(),
        ),
    ];
    if !settings.client_secret.is_empty() {
        form.push(("client_secret".into(), settings.client_secret.into()));
    }
    settings
        .transport
        .post_form(
            TokenRequest {
                url: "https://oauth2.googleapis.com/token".into(),
                form,
                accept_json: true,
            },
            cancel,
        )
        .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn authorization_requires_loopback_and_s256() {
        assert!(
            authorization(
                "id",
                "https://evil.example/cb",
                crate::YouTubeScope::Readonly
            )
            .is_err()
        );
        let auth = authorization(
            "id",
            "http://127.0.0.1:1234/cb",
            crate::YouTubeScope::Readonly,
        )
        .unwrap();
        let pairs: std::collections::HashMap<_, _> = auth.url.query_pairs().collect();
        assert_eq!(
            pairs.get("code_challenge_method").map(|s| s.as_ref()),
            Some("S256")
        );
        assert_eq!(
            pairs.get("state").map(|s| s.as_ref()),
            Some(auth.state.expose_secret())
        );
    }
}
