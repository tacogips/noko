//! Scoped Google OAuth using private profile storage and an injected environment.
use noko_clock::{Clock, SystemClock};
use noko_google_auth::{
    OAuthClient, SecretString,
    bootstrap::{Bootstrap, GoogleTokenPaths, production_token_provider},
    callback::{CallbackResult, CallbackServer},
    client_config::{OAuthClientConfig, ValidatedRedirectUri, validate_full_client},
    env::{ClientSource, ProfileName, oauth_client_source},
    gcloud::TokioProcessRunner,
    product::GoogleProduct,
    storage::{FsafePrivateStorage, PrivateStorage, StorageError},
};
use noko_oauth::{
    BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner, generate_pkce_os, generate_state_os,
};
use noko_plugin_gmarketing_core::MarketingMode;
use noko_tool_kit::{EnvMap, ProgressWriter, RunResult};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Progress;
impl ProgressWriter for Progress {
    fn write_progress(&self, message: &str) {
        eprint!("{message}");
    }
}

fn role(mode: MarketingMode) -> &'static str {
    match mode {
        MarketingMode::Reader => "reader",
        MarketingMode::Writer => "writer",
        MarketingMode::Deleter => "deleter",
        MarketingMode::Admin => "admin",
    }
}
fn paths(
    env: &EnvMap,
    mode: MarketingMode,
    product: &str,
    profile: Option<&str>,
) -> Result<(PathBuf, Option<ProfileName>), ()> {
    let profile = profile
        .map(ProfileName::parse)
        .transpose()
        .map_err(|_| ())?;
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Marketing,
        role(mode),
        profile.as_ref().map(ProfileName::as_str),
        Some(product),
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map_err(|_| ())?;
    Ok((bootstrap.profile_dir, profile))
}
fn client_config(
    env: &EnvMap,
    profile: Option<&ProfileName>,
    storage: &FsafePrivateStorage,
) -> Result<OAuthClientConfig, ()> {
    let source = oauth_client_source(env, GoogleProduct::Marketing, profile)
        .map_err(|_| ())?
        .ok_or(())?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage.read(std::path::Path::new(path)).map_err(|_| ())?,
    };
    validate_full_client(&bytes).map_err(|_| ())
}
pub(crate) fn validate_scope_configuration(env: &EnvMap) -> Result<(), AuthenticationError> {
    if env.contains_key("GOOGLE_MARKETING_GATEWAY_SCOPE")
        || env.contains_key("NOKO_GOOGLE_MARKETING_SCOPE")
    {
        return Err(AuthenticationError::UnsupportedScopeConfiguration);
    }
    Ok(())
}

async fn token(
    env: &EnvMap,
    mode: MarketingMode,
    product: &str,
    profile: Option<&str>,
    cancel: CancellationToken,
) -> Result<SecretString, ()> {
    validate_scope_configuration(env).map_err(|_| ())?;
    let (dir, selected) = paths(env, mode, product, profile)?;
    let storage = Arc::new(FsafePrivateStorage::default());
    let config = client_config(env, selected.as_ref(), &storage)?;
    let paths = GoogleTokenPaths {
        stored: dir.join("token.json"),
        legacy: dir.join("legacy-token.json"),
        revocation_sentinel: dir.join("token.revoked"),
    };
    let (_, provider) = production_token_provider(
        env,
        GoogleProduct::Marketing,
        selected.as_ref(),
        paths,
        &config,
        storage,
        cancel,
    )
    .await
    .map_err(|_| ())?;
    provider.token(false).await.map_err(|_| ())
}

/// Authentication could not be completed without exposing credential details.
#[derive(Debug, thiserror::Error)]
pub enum AuthenticationError {
    #[error("Authentication failed")]
    AuthenticationFailed,
    #[error("Unsupported scope configuration")]
    UnsupportedScopeConfiguration,
}

/// Resolve a stored or explicit token without consulting the process environment.
pub async fn access_token(
    env: &EnvMap,
    mode: MarketingMode,
    product: &str,
    profile: Option<&str>,
) -> Result<SecretString, AuthenticationError> {
    validate_scope_configuration(env)?;
    token(env, mode, product, profile, CancellationToken::new())
        .await
        .map_err(|_| AuthenticationError::AuthenticationFailed)
}

async fn login(
    env: &EnvMap,
    mode: MarketingMode,
    product: &str,
    profile: Option<&str>,
    no_browser: bool,
) -> Result<(), ()> {
    let product_enum = super::parse_product(product).ok_or(())?;
    let scopes = super::product_scopes(mode, product_enum).ok_or(())?;
    let (dir, selected) = paths(env, mode, product, profile)?;
    let storage = FsafePrivateStorage::default();
    let config = client_config(env, selected.as_ref(), &storage)?;
    let (client_id, client_secret, auth_uri, redirects) = match config {
        OAuthClientConfig::Installed {
            client_id,
            auth_uri,
            redirects,
            ..
        } => (client_id, SecretString::new(""), auth_uri, redirects),
        OAuthClientConfig::Web {
            client_id,
            client_secret,
            auth_uri,
            redirects,
            ..
        } => (client_id, client_secret, auth_uri, redirects),
    };
    let redirect = redirects
        .into_iter()
        .find_map(|r| match r {
            ValidatedRedirectUri::HttpLoopback(url) if url.port().is_some() => Some(url),
            _ => None,
        })
        .ok_or(())?;
    let host = redirect
        .host_str()
        .ok_or(())?
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_owned();
    let state = generate_state_os().map_err(|_| ())?;
    let (verifier, challenge) = generate_pkce_os(32).map_err(|_| ())?;
    let server = CallbackServer::bind(
        host,
        redirect.port().ok_or(())?,
        redirect.path().to_owned(),
        state.expose_secret().to_owned(),
    )
    .await
    .map_err(|_| ())?;
    let mut url = auth_uri;
    url.query_pairs_mut()
        .append_pair("client_id", &client_id)
        .append_pair("redirect_uri", redirect.as_str())
        .append_pair("response_type", "code")
        .append_pair("scope", &scopes.join(" "))
        .append_pair("access_type", "offline")
        .append_pair("state", state.expose_secret())
        .append_pair("code_challenge", &challenge.0)
        .append_pair("code_challenge_method", "S256");
    let cancel = CancellationToken::new();
    let browser = PlatformBrowserOpener {
        spawner: TokioProcessSpawner,
        clock: Box::new(SystemClock),
    };
    browser
        .present(url.as_str(), env, no_browser, &mut Progress, cancel.clone())
        .await
        .map_err(|_| ())?;
    let code = match server
        .accept(&SystemClock, Duration::from_secs(300), cancel.clone())
        .await
        .map_err(|_| ())?
    {
        CallbackResult::Code(code) => SecretString::new(code),
        CallbackResult::Error(_) => return Err(()),
    };
    let response = OAuthClient::default()
        .exchange_code(
            &client_id,
            &client_secret,
            &code,
            redirect.as_str(),
            &verifier.0,
            cancel.clone(),
        )
        .await
        .map_err(|_| ())?;
    if let Some(granted) = &response.scope {
        let actual: std::collections::BTreeSet<_> = granted.split_whitespace().collect();
        let expected: std::collections::BTreeSet<_> = scopes.iter().map(String::as_str).collect();
        if actual != expected {
            return Err(());
        }
    }
    let refresh = response.refresh_token.ok_or(())?;
    let lifetime = response.expires_in.filter(|v| *v > 0).ok_or(())?;
    let expires_at = (SystemClock.now().timestamp().max(0) as u64).saturating_add(lifetime);
    let data = zeroize::Zeroizing::new(serde_json::to_vec(&serde_json::json!({"access_token":response.access_token.expose_secret(),"refresh_token":refresh.expose_secret(),"expires_at":expires_at})).map_err(|_| ())?);
    let path = env
        .get("NOKO_GOOGLE_MARKETING_CONFIG_PATH")
        .and_then(|_| env.get("NOKO_GOOGLE_MARKETING_CONFIG_TOKEN_PATH"))
        .map(PathBuf::from)
        .unwrap_or_else(|| dir.join("token.json"));
    let guard = storage.lock_refresh(&path, cancel).await.map_err(|_| ())?;
    guard.write(&data).map_err(|_| ())?;
    match storage.delete(&dir.join("token.revoked")) {
        Ok(()) | Err(StorageError::NotFound) => Ok(()),
        Err(_) => Err(()),
    }
}

async fn logout(
    env: &EnvMap,
    mode: MarketingMode,
    product: &str,
    profile: Option<&str>,
) -> Result<(), ()> {
    let (dir, _) = paths(env, mode, product, profile)?;
    let storage = FsafePrivateStorage::default();
    let path = env
        .get("NOKO_GOOGLE_MARKETING_CONFIG_PATH")
        .and_then(|_| env.get("NOKO_GOOGLE_MARKETING_CONFIG_TOKEN_PATH"))
        .map(PathBuf::from)
        .unwrap_or_else(|| dir.join("token.json"));
    let _guard = storage
        .lock_refresh(&path, CancellationToken::new())
        .await
        .map_err(|_| ())?;
    storage
        .write(&dir.join("token.revoked"), b"revoked\n")
        .map_err(|_| ())?;
    match storage.delete(&path) {
        Ok(()) | Err(StorageError::NotFound) => Ok(()),
        Err(_) => Err(()),
    }
}

/// Execute scoped OAuth login, status, or logout.
pub async fn run(args: &[String], env: &EnvMap, mode: MarketingMode) -> RunResult {
    if validate_scope_configuration(env).is_err() {
        return RunResult {
            stdout: vec![],
            stderr: b"Unsupported scope configuration\n".to_vec(),
            exit_code: 2,
        };
    }
    let result = async {
        let action = args.get(1).ok_or(())?;
        let flags = super::parse_flags(args.get(2..).ok_or(())?).map_err(|_| ())?;
        super::check_allowed(&flags, &["--product", "--profile", "--no-browser"])
            .map_err(|_| ())?;
        let product = flags
            .get("--product")
            .and_then(Option::as_deref)
            .unwrap_or("google-ads");
        let profile = flags.get("--profile").and_then(Option::as_deref);
        if super::product_scopes(mode, super::parse_product(product).ok_or(())?).is_none() {
            return Err(());
        }
        match action.as_str() {
            "login" => {
                login(
                    env,
                    mode,
                    product,
                    profile,
                    flags.contains_key("--no-browser"),
                )
                .await?
            }
            "status" => {
                token(env, mode, product, profile, CancellationToken::new()).await?;
            }
            "logout" => logout(env, mode, product, profile).await?,
            _ => return Err(()),
        }
        Ok::<_, ()>(())
    }
    .await;
    match result {
        Ok(()) => RunResult {
            stdout: b"{\"status\":\"ok\"}\n".to_vec(),
            stderr: vec![],
            exit_code: 0,
        },
        Err(()) => RunResult {
            stdout: vec![],
            stderr: b"Authentication failed\n".to_vec(),
            exit_code: 4,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn product_and_role_profiles_are_isolated() {
        let env = EnvMap::from([("HOME".to_owned(), "/home/test".to_owned())]);
        let (reader, _) = paths(&env, MarketingMode::Reader, "adsense", None).unwrap();
        let (writer, _) = paths(&env, MarketingMode::Writer, "google-ads", None).unwrap();
        assert_ne!(reader, writer);
        assert!(paths(&env, MarketingMode::Reader, "adsense", Some("../bad")).is_err());
    }
    #[tokio::test]
    async fn rejects_scope_override_before_oauth_or_storage() {
        let args = [
            "auth",
            "login",
            "--product",
            "google-ads",
            "--scope",
            "cloud",
        ]
        .map(str::to_owned);
        let result = run(&args, &EnvMap::new(), MarketingMode::Reader).await;
        assert_ne!(result.exit_code, 0);
    }
    #[tokio::test]
    async fn rejects_environment_scope_override_before_auth() {
        let args = ["auth", "logout", "--product", "adsense"].map(str::to_owned);
        for key in [
            "GOOGLE_MARKETING_GATEWAY_SCOPE",
            "NOKO_GOOGLE_MARKETING_SCOPE",
        ] {
            let env = EnvMap::from([(key.to_owned(), "synthetic".to_owned())]);
            let result = run(&args, &env, MarketingMode::Reader).await;
            assert_eq!(result.exit_code, 2);
            assert!(String::from_utf8_lossy(&result.stderr).contains("scope configuration"));
            assert!(matches!(
                access_token(&env, MarketingMode::Reader, "adsense", None).await,
                Err(AuthenticationError::UnsupportedScopeConfiguration)
            ));
        }
    }
    #[tokio::test]
    async fn status_uses_explicit_injected_token() {
        let client = r#"{"installed":{"client_id":"id","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:50000/callback"]}}"#;
        let env = EnvMap::from([
            ("HOME".to_owned(), "/home/test".to_owned()),
            (
                "NOKO_GOOGLE_MARKETING_OAUTH_CLIENT_JSON".to_owned(),
                client.to_owned(),
            ),
            (
                "NOKO_GOOGLE_MARKETING_ACCESS_TOKEN".to_owned(),
                "test-token".to_owned(),
            ),
        ]);
        let args = ["auth", "status", "--product", "google-ads"].map(str::to_owned);
        assert_eq!(run(&args, &env, MarketingMode::Reader).await.exit_code, 0);
    }
}
