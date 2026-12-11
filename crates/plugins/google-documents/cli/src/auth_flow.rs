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
use noko_oauth::{BrowserOpener, generate_pkce_os, generate_state_os};
use noko_plugin_gdocs_core::{DocProduct, DocRole};

use noko_tool_kit::{EnvMap, ProgressWriter};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Progress;
impl ProgressWriter for Progress {
    fn write_progress(&self, message: &str) {
        eprint!("{message}");
    }
}

fn role(mode: DocRole) -> &'static str {
    match mode {
        DocRole::Reader => "reader",
        DocRole::Writer => "writer",
    }
}
fn paths(
    env: &EnvMap,
    product: DocProduct,
    mode: DocRole,
    profile: Option<&str>,
) -> Result<(PathBuf, Option<ProfileName>), ()> {
    let profile = profile
        .map(ProfileName::parse)
        .transpose()
        .map_err(|_| ())?;
    let bootstrap = Bootstrap::resolve(
        google_product(product),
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
    product: DocProduct,
    profile: Option<&ProfileName>,
    storage: &FsafePrivateStorage,
) -> Result<OAuthClientConfig, ()> {
    let source = oauth_client_source(env, google_product(product), profile)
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
    product: DocProduct,
    mode: DocRole,
    profile: Option<&str>,
    cancel: CancellationToken,
    force_refresh: bool,
) -> Result<SecretString, ()> {
    if !force_refresh
        && let Some(token) =
            noko_google_auth::env::explicit_access_token(env, google_product(product), None)
                .map_err(|_| ())?
        && !token.is_empty()
    {
        return Ok(SecretString::new(token));
    }
    let (dir, selected) = paths(env, product, mode, profile)?;
    let storage = Arc::new(FsafePrivateStorage::default());
    let config = client_config(env, product, selected.as_ref(), &storage)?;
    let paths = GoogleTokenPaths {
        stored: dir.join("token.json"),
        legacy: dir.join("legacy-token.json"),
        revocation_sentinel: dir.join("token.revoked"),
    };
    #[cfg(feature = "loopback-test")]
    if let Some(endpoint) = env.get("NOKO_GDOCS_TEST_LOOPBACK") {
        return loopback_test::token(
            env,
            product,
            selected.as_ref(),
            paths,
            &config,
            storage,
            cancel,
            endpoint,
            force_refresh,
        )
        .await;
    }
    let (_, provider) = production_token_provider(
        env,
        google_product(product),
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

#[cfg(feature = "loopback-test")]
#[path = "auth_loopback_test.rs"]
mod loopback_test;

/// Authentication could not be completed without exposing credential details.
#[derive(Debug, thiserror::Error)]
#[error("Authentication failed")]
pub struct AuthenticationError;

/// Resolve a stored or explicit token without consulting the process environment.
pub async fn access_token(
    env: &EnvMap,
    product: DocProduct,
    mode: DocRole,
    force: bool,
) -> Result<SecretString, AuthenticationError> {
    token(env, product, mode, None, CancellationToken::new(), force)
        .await
        .map_err(|_| AuthenticationError)
}

async fn login(
    env: &EnvMap,
    product: DocProduct,
    mode: DocRole,
    profile: Option<&str>,
    no_browser: bool,
    browser: &dyn BrowserOpener,
    oauth: &OAuthClient,
) -> Result<(), ()> {
    let scopes = [noko_plugin_gdocs_core::scope(product, mode).to_owned()];
    let (dir, selected) = paths(env, product, mode, profile)?;
    let storage = FsafePrivateStorage::default();
    let config = client_config(env, product, selected.as_ref(), &storage)?;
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
    let response = oauth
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
    {
        let granted = response.scope.as_ref().ok_or(())?;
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

async fn logout(
    env: &EnvMap,
    product: DocProduct,
    mode: DocRole,
    profile: Option<&str>,
) -> Result<(), ()> {
    let (dir, _) = paths(env, product, mode, profile)?;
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
    product: DocProduct,
    writer: DocRole,
    opener: &dyn BrowserOpener,
    no_browser: bool,
) -> Result<(), AuthenticationError> {
    let result = match action {
        "login" => {
            login(
                env,
                product,
                writer,
                None,
                no_browser,
                opener,
                &OAuthClient::default(),
            )
            .await
        }
        "status" => token(env, product, writer, None, CancellationToken::new(), false)
            .await
            .map(|_| ()),
        "refresh" => token(env, product, writer, None, CancellationToken::new(), true)
            .await
            .map(|_| ()),
        "logout" => logout(env, product, writer, None).await,
        _ => Err(()),
    };
    result.map_err(|_| AuthenticationError)
}

fn google_product(product: DocProduct) -> GoogleProduct {
    match product {
        DocProduct::Docs => GoogleProduct::Docs,
        DocProduct::Sheets => GoogleProduct::Sheets,
        DocProduct::Drive => GoogleProduct::Drive,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{future::Future, pin::Pin, sync::Mutex};
    struct FakeBrowser(Mutex<Option<String>>);
    impl BrowserOpener for FakeBrowser {
        fn present<'a>(
            &'a self,
            url: &'a str,
            _: &'a EnvMap,
            _: bool,
            _: &'a mut dyn ProgressWriter,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<(), noko_oauth::OAuthError>> + Send + 'a>> {
            Box::pin(async move {
                use tokio::io::AsyncWriteExt;
                let parsed = url::Url::parse(url).unwrap();
                let pairs: std::collections::HashMap<_, _> =
                    parsed.query_pairs().into_owned().collect();
                let redirect = url::Url::parse(&pairs["redirect_uri"]).unwrap();
                let mut socket =
                    tokio::net::TcpStream::connect(("127.0.0.1", redirect.port().unwrap()))
                        .await
                        .unwrap();
                socket.write_all(format!("GET {}?error=access_denied&state={} HTTP/1.1\r\nHost: localhost\r\n\r\n", redirect.path(), pairs["state"]).as_bytes()).await.unwrap();
                *self.0.lock().unwrap() = Some(url.to_owned());
                Ok(())
            })
        }
    }
    #[tokio::test]
    async fn login_uses_pkce_and_exact_role_scope_without_opening_browser() {
        for (product, role, prefix) in [
            (DocProduct::Docs, DocRole::Reader, "NOKO_GOOGLE_DOCS"),
            (DocProduct::Sheets, DocRole::Writer, "NOKO_GOOGLE_SHEETS"),
            (DocProduct::Drive, DocRole::Writer, "NOKO_GOOGLE_DRIVE"),
        ] {
            let home = tempfile::tempdir().unwrap();
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            drop(listener);
            let env = EnvMap::from([
                ("HOME".into(), home.path().to_string_lossy().into_owned()),
                (
                    format!("{prefix}_OAUTH_CLIENT_JSON"),
                    format!(
                        r#"{{"installed":{{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:{port}/callback"]}}}}"#
                    ),
                ),
            ]);
            let opener = FakeBrowser(Mutex::new(None));
            assert!(
                run("login", &env, product, role, &opener, false)
                    .await
                    .is_err()
            );
            let url = opener.0.lock().unwrap().clone().unwrap();
            let parsed = url::Url::parse(&url).unwrap();
            let pairs: std::collections::HashMap<_, _> =
                parsed.query_pairs().into_owned().collect();
            assert_eq!(pairs["scope"], noko_plugin_gdocs_core::scope(product, role));
            assert_eq!(pairs["code_challenge_method"], "S256");
            assert!(!pairs["state"].is_empty());
        }
    }
    struct SuccessBrowser;
    impl BrowserOpener for SuccessBrowser {
        fn present<'a>(
            &'a self,
            url: &'a str,
            _: &'a EnvMap,
            _: bool,
            _: &'a mut dyn ProgressWriter,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<(), noko_oauth::OAuthError>> + Send + 'a>> {
            Box::pin(async move {
                use tokio::io::AsyncWriteExt;
                let url = url::Url::parse(url).unwrap();
                let pairs: std::collections::HashMap<_, _> =
                    url.query_pairs().into_owned().collect();
                let redirect = url::Url::parse(&pairs["redirect_uri"]).unwrap();
                let mut socket =
                    tokio::net::TcpStream::connect(("127.0.0.1", redirect.port().unwrap()))
                        .await
                        .unwrap();
                socket.write_all(format!("GET {}?code=synthetic-code&state={} HTTP/1.1\r\nHost: localhost\r\n\r\n", redirect.path(), pairs["state"]).as_bytes()).await.unwrap();
                Ok(())
            })
        }
    }

    struct MockExchange(Mutex<Vec<noko_oauth::TokenRequest>>);
    impl noko_oauth::HttpTransport for MockExchange {
        fn post_form<'a>(
            &'a self,
            request: noko_oauth::TokenRequest,
            _: CancellationToken,
        ) -> Pin<
            Box<
                dyn Future<Output = Result<noko_oauth::TokenResponse, noko_oauth::OAuthError>>
                    + Send
                    + 'a,
            >,
        > {
            self.0.lock().unwrap().push(request);
            Box::pin(async {
                Ok(noko_oauth::TokenResponse {
                status: 200,
                body: serde_json::json!({"access_token":"synthetic", "refresh_token":"refresh", "expires_in":3600,
                    "scope": noko_plugin_gdocs_core::scope(DocProduct::Docs, DocRole::Reader)}).to_string().into_bytes(),
            })
            })
        }
    }

    #[tokio::test]
    async fn login_exchanges_callback_with_pkce_using_injected_oauth() {
        let home = tempfile::tempdir().unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let env = EnvMap::from([
            ("HOME".into(), home.path().to_string_lossy().into_owned()),
            (
                "NOKO_GOOGLE_DOCS_OAUTH_CLIENT_JSON".into(),
                format!(
                    r#"{{"installed":{{"client_id":"fixture","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:{port}/callback"]}}}}"#
                ),
            ),
        ]);
        let transport = Arc::new(MockExchange(Mutex::new(Vec::new())));
        let oauth = OAuthClient::new(transport.clone(), "https://oauth2.googleapis.com/token");
        login(
            &env,
            DocProduct::Docs,
            DocRole::Reader,
            None,
            true,
            &SuccessBrowser,
            &oauth,
        )
        .await
        .unwrap();
        let requests = transport.0.lock().unwrap();
        assert_eq!(requests.len(), 1);
        let fields: std::collections::HashMap<_, _> = requests[0].form.iter().cloned().collect();
        assert_eq!(fields["grant_type"], "authorization_code");
        assert_eq!(fields["code"], "synthetic-code");
        assert!(!fields["code_verifier"].is_empty());
    }
    #[tokio::test]
    async fn refresh_codec_sends_mocked_refresh_grant() {
        use noko_google_auth::storage::{GoogleOAuthTokenCodec, StoredTokenCodec};
        let transport = Arc::new(MockExchange(Mutex::new(Vec::new())));
        let codec = GoogleOAuthTokenCodec::new(
            "fixture-client".into(),
            None,
            transport.clone(),
            Arc::new(SystemClock),
        )
        .unwrap();
        let stored =
            br#"{"access_token":"expired", "refresh_token":"fixture-refresh", "expires_at":1}"#
                .to_vec();
        let updated = codec
            .refresh(stored, CancellationToken::new())
            .await
            .unwrap();
        let updated: serde_json::Value = serde_json::from_slice(&updated).unwrap();
        assert_eq!(updated["access_token"], "synthetic");
        let requests = transport.0.lock().unwrap();
        let fields: std::collections::HashMap<_, _> = requests[0].form.iter().cloned().collect();
        assert_eq!(fields["grant_type"], "refresh_token");
        assert_eq!(fields["refresh_token"], "fixture-refresh");
    }

    #[tokio::test]
    async fn expired_stored_token_refreshes_before_successful_api_request() {
        use noko_google_auth::{
            http_auth::TokenProvider,
            storage::{GoogleOAuthTokenCodec, StoredTokenProvider},
        };
        use noko_httpx::HttpDoer;
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{header, method, path},
        };

        let home = tempfile::tempdir().unwrap();
        let env = EnvMap::from([("HOME".into(), home.path().to_string_lossy().into_owned())]);
        let (profile, _) = paths(&env, DocProduct::Docs, DocRole::Reader, None).unwrap();
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&profile)
            .unwrap();
        let token_path = profile.join("token.json");
        let storage = Arc::new(FsafePrivateStorage::default());
        storage
            .write(
                &token_path,
                br#"{"access_token":"expired", "refresh_token":"fixture-refresh", "expires_at":1}"#,
            )
            .unwrap();
        let exchange = Arc::new(MockExchange(Mutex::new(Vec::new())));
        let clock = Arc::new(SystemClock);
        let codec = Arc::new(
            GoogleOAuthTokenCodec::new(
                "fixture-client".into(),
                None,
                exchange.clone(),
                clock.clone(),
            )
            .unwrap(),
        );
        let provider = StoredTokenProvider::new(
            storage.clone(),
            token_path.clone(),
            codec,
            clock,
            CancellationToken::new(),
        );
        let access = provider.token(false).await.unwrap();
        assert_eq!(access.expose_secret(), "synthetic");
        let persisted: serde_json::Value =
            serde_json::from_slice(&storage.read(&token_path).unwrap()).unwrap();
        assert_eq!(persisted["access_token"], "synthetic");
        assert_eq!(exchange.0.lock().unwrap().len(), 1);

        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/document"))
            .and(header("authorization", "Bearer synthetic"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"documentId":"fixture"})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let request = http::Request::get(format!("{}/document", server.uri()))
            .header(
                "authorization",
                format!("Bearer {}", access.expose_secret()),
            )
            .body(bytes::Bytes::new())
            .unwrap();
        let response = noko_plugin_gdocs_core::transport(Default::default())
            .execute(request, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(response.status(), http::StatusCode::OK);
    }
}
