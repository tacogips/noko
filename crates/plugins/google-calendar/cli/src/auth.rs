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

use noko_tool_kit::{EnvMap, ProgressWriter};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Progress;
impl ProgressWriter for Progress {
    fn write_progress(&self, message: &str) {
        eprint!("{message}");
    }
}

fn role(mode: bool) -> &'static str {
    match mode {
        false => "reader",
        true => "writer",
    }
}
fn paths(
    env: &EnvMap,
    mode: bool,
    profile: Option<&str>,
) -> Result<(PathBuf, Option<ProfileName>), ()> {
    let profile = profile
        .map(ProfileName::parse)
        .transpose()
        .map_err(|_| ())?;
    let bootstrap = Bootstrap::resolve(
        GoogleProduct::Calendar,
        role(mode),
        profile.as_ref().map(ProfileName::as_str),
        None,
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
    let source = oauth_client_source(env, GoogleProduct::Calendar, profile)
        .map_err(|_| ())?
        .ok_or(())?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage.read(std::path::Path::new(path)).map_err(|_| ())?,
    };
    validate_full_client(&bytes).map_err(|_| ())
}
async fn token(
    env: &EnvMap,
    mode: bool,
    profile: Option<&str>,
    cancel: CancellationToken,
    force_refresh: bool,
) -> Result<SecretString, ()> {
    if !force_refresh
        && let Some(token) =
            noko_google_auth::env::explicit_access_token(env, GoogleProduct::Calendar, None)
                .map_err(|_| ())?
        && !token.is_empty()
    {
        return Ok(SecretString::new(token));
    }
    let (dir, selected) = paths(env, mode, profile)?;
    let storage = Arc::new(FsafePrivateStorage::default());
    let config = client_config(env, selected.as_ref(), &storage)?;
    let paths = GoogleTokenPaths {
        stored: dir.join("token.json"),
        legacy: dir.join("legacy-token.json"),
        revocation_sentinel: dir.join("token.revoked"),
    };
    let (_, provider) = production_token_provider(
        env,
        GoogleProduct::Calendar,
        selected.as_ref(),
        paths,
        &config,
        storage,
        cancel,
    )
    .await
    .map_err(|_| ())?;
    provider.token(force_refresh).await.map_err(|_| ())
}

/// Authentication could not be completed without exposing credential details.
#[derive(Debug, thiserror::Error)]
#[error("Authentication failed")]
pub struct AuthenticationError;

/// Resolve a stored or explicit token without consulting the process environment.
pub async fn access_token(env: &EnvMap, mode: bool) -> Result<SecretString, AuthenticationError> {
    token(env, mode, None, CancellationToken::new(), false)
        .await
        .map_err(|_| AuthenticationError)
}

async fn login(
    env: &EnvMap,
    mode: bool,
    profile: Option<&str>,
    no_browser: bool,
    browser: &dyn BrowserOpener,
) -> Result<(), ()> {
    let scopes = noko_google_auth::product::scopes_for(
        GoogleProduct::Calendar,
        if mode {
            noko_google_auth::product::GoogleRole::Writer
        } else {
            noko_google_auth::product::GoogleRole::Reader
        },
        None,
    )
    .ok_or(())?;
    let (dir, selected) = paths(env, mode, profile)?;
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
        if !expected.is_subset(&actual) {
            return Err(());
        }
    }
    let refresh = response.refresh_token.ok_or(())?;
    let lifetime = response.expires_in.filter(|v| *v > 0).ok_or(())?;
    let expires_at = (SystemClock.now().timestamp().max(0) as u64).saturating_add(lifetime);
    let data = zeroize::Zeroizing::new(serde_json::to_vec(&serde_json::json!({"access_token":response.access_token.expose_secret(),"refresh_token":refresh.expose_secret(),"expires_at":expires_at})).map_err(|_| ())?);
    let path = dir.join("token.json");
    let guard = storage.lock_refresh(&path, cancel).await.map_err(|_| ())?;
    guard.write(&data).map_err(|_| ())?;
    match storage.delete(&dir.join("token.revoked")) {
        Ok(()) | Err(StorageError::NotFound) => Ok(()),
        Err(_) => Err(()),
    }
}

async fn logout(env: &EnvMap, mode: bool, profile: Option<&str>) -> Result<(), ()> {
    let (dir, _) = paths(env, mode, profile)?;
    let storage = FsafePrivateStorage::default();
    let path = dir.join("token.json");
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

/// Execute an authentication action with an injected browser opener.
pub async fn run(
    action: &str,
    env: &EnvMap,
    writer: bool,
    opener: &dyn BrowserOpener,
    no_browser: bool,
) -> Result<(), AuthenticationError> {
    let result = match action {
        "login" => login(env, writer, None, no_browser, opener).await,
        "status" => token(env, writer, None, CancellationToken::new(), false)
            .await
            .map(|_| ()),
        "refresh" => token(env, writer, None, CancellationToken::new(), true)
            .await
            .map(|_| ()),
        "logout" => logout(env, writer, None).await,
        _ => Err(()),
    };
    result.map_err(|_| AuthenticationError)
}

/// Run an action using the platform browser implementation.
pub async fn run_platform(
    action: &str,
    env: &EnvMap,
    writer: bool,
) -> Result<(), AuthenticationError> {
    let opener = PlatformBrowserOpener {
        spawner: TokioProcessSpawner,
        clock: Box::new(SystemClock),
    };
    run(action, env, writer, &opener, false).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn environment(home: &std::path::Path) -> EnvMap {
        EnvMap::from([
            ("HOME".to_owned(), home.to_string_lossy().into_owned()),
            ("NOKO_GOOGLE_CALENDAR_OAUTH_CLIENT_JSON".to_owned(), r#"{"installed":{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:50000/callback"]}}"#.to_owned()),
        ])
    }

    #[tokio::test]
    async fn migrates_legacy_once_and_logout_prevents_reuse() {
        let root = tempfile::tempdir().unwrap();
        let env = environment(root.path());
        let (dir, _) = paths(&env, false, None).unwrap();
        let storage = FsafePrivateStorage::default();
        storage.write(&dir.join("legacy-token.json"), br#"{"access_token":"synthetic","refresh_token":"synthetic-refresh","expires_at":4102444800}"#).unwrap();
        assert_eq!(
            access_token(&env, false).await.unwrap().expose_secret(),
            "synthetic"
        );
        assert!(storage.exists(&dir.join("token.json")).unwrap());
        assert!(storage.exists(&dir.join("token.revoked")).unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(dir.join("token.json"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
        }
        logout(&env, false, None).await.unwrap();
        assert!(access_token(&env, false).await.is_err());
    }

    struct CapturingOpener(std::sync::Mutex<Option<String>>);

    impl BrowserOpener for CapturingOpener {
        fn present<'a>(
            &'a self,
            url: &'a str,
            _env: &'a EnvMap,
            _no_open: bool,
            _progress: &'a mut dyn ProgressWriter,
            _cancel: CancellationToken,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<(), noko_oauth::OAuthError>> + Send + 'a>,
        > {
            Box::pin(async move {
                use tokio::io::AsyncWriteExt;
                let parsed = url::Url::parse(url).unwrap();
                let pairs: std::collections::HashMap<_, _> =
                    parsed.query_pairs().into_owned().collect();
                let redirect = url::Url::parse(&pairs["redirect_uri"]).unwrap();
                let state = &pairs["state"];
                let mut stream =
                    tokio::net::TcpStream::connect(("127.0.0.1", redirect.port().unwrap()))
                        .await
                        .unwrap();
                stream.write_all(format!("GET {}?error=access_denied&state={} HTTP/1.1\r\nHost: localhost\r\n\r\n", redirect.path(), state).as_bytes()).await.unwrap();
                *self.0.lock().unwrap() = Some(url.to_owned());
                Ok(())
            })
        }
    }

    #[tokio::test]
    async fn login_requests_freebusy_scope_and_pkce_for_both_roles() {
        for writer in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            drop(listener);
            let mut env = environment(root.path());
            env.insert("NOKO_GOOGLE_CALENDAR_OAUTH_CLIENT_JSON".to_owned(), format!(r#"{{"installed":{{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:{port}/callback"]}}}}"#));
            let opener = CapturingOpener(std::sync::Mutex::new(None));
            assert!(run("login", &env, writer, &opener, false).await.is_err());
            let captured = opener.0.lock().unwrap().clone().unwrap();
            let parsed = url::Url::parse(&captured).unwrap();
            let pairs: std::collections::HashMap<_, _> =
                parsed.query_pairs().into_owned().collect();
            assert!(
                pairs["scope"]
                    .split_whitespace()
                    .any(|s| s == "https://www.googleapis.com/auth/calendar.freebusy")
            );
            assert_eq!(pairs["code_challenge_method"], "S256");
            assert!(!pairs["state"].is_empty());
            assert!(!pairs["code_challenge"].is_empty());
        }
    }

    #[tokio::test]
    async fn explicit_token_does_not_require_client_configuration() {
        let env = EnvMap::from([(
            "NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN".to_owned(),
            "synthetic".to_owned(),
        )]);
        assert_eq!(
            access_token(&env, false).await.unwrap().expose_secret(),
            "synthetic"
        );
    }
}
