use noko_google_auth::{
    OAuthClient, SecretString,
    bootstrap::Bootstrap,
    callback::{CallbackResult, CallbackServer},
    client_config::{OAuthClientConfig, ValidatedRedirectUri, validate_full_client},
    env::{self, ClientSource, ExternalSource},
    gcloud::TokioProcessRunner,
    product::{GoogleProduct, GoogleRole, scopes_for},
    storage::{FsafePrivateStorage, PrivateStorage, StorageError},
};
use noko_oauth::{BrowserOpener, HttpTransport, TokenRequest, generate_pkce_os, generate_state_os};
use noko_plugin_gservice_cli::{self as cli, TierHandler, serde_json};
use noko_tool_kit::{EnvMap, ProgressWriter};
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

pub struct AuthHandler<B> {
    pub browser: B,
    pub transport: Arc<dyn HttpTransport>,
    pub token_url: String,
    pub revoke_url: String,
}
struct Progress;
impl ProgressWriter for Progress {
    fn write_progress(&self, message: &str) {
        eprint!("{message}");
    }
}

fn directory(env: &EnvMap) -> Result<PathBuf, String> {
    Bootstrap::resolve(
        GoogleProduct::Service,
        "cloud",
        None,
        None,
        env,
        FsafePrivateStorage::default(),
        TokioProcessRunner,
    )
    .map(|b| b.profile_dir)
    .map_err(|_| "Authentication failed".into())
}
fn config(env: &EnvMap, storage: &FsafePrivateStorage) -> Result<OAuthClientConfig, String> {
    let source = env::oauth_client_source(env, GoogleProduct::Service, None)
        .map_err(|_| "Authentication failed")?
        .ok_or("Authentication failed")?;
    let bytes = match source {
        ClientSource::Json(value) => value.as_bytes().to_vec(),
        ClientSource::Path(path) => storage
            .read(Path::new(path))
            .map_err(|_| "Authentication failed")?,
    };
    validate_full_client(&bytes).map_err(|_| "Authentication failed".into())
}

impl<B: BrowserOpener> TierHandler for AuthHandler<B> {
    fn credentials(&self) -> Vec<&str> {
        vec![]
    }
    fn handle<'a>(
        &'a self,
        args: &'a [String],
        env: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            let action = args.get(1).ok_or("Unknown command")?;
            let flags = cli::parse_flags(&args[2..]).map_err(str::to_owned)?;
            cli::check_allowed(
                &flags,
                if action == "login" {
                    &["--no-browser"]
                } else {
                    &[]
                },
            )
            .map_err(str::to_owned)?;
            match action.as_str() {
                "status" => {
                    cli::access_token_with_oauth(
                        env,
                        cli::Tier::Auth,
                        OAuthClient::new(self.transport.clone(), &self.token_url),
                        false,
                    )
                    .await?;
                    let (kind, backend) =
                        match env::explicit_credential(env, GoogleProduct::Service, None)
                            .map_err(|_| "Authentication failed")?
                        {
                            Some((
                                ExternalSource::ServiceAccountJson
                                | ExternalSource::ServiceAccountPath,
                                _,
                            )) => ("SERVICE_ACCOUNT", "CUSTOM"),
                            Some((
                                ExternalSource::TokenStoreJson | ExternalSource::TokenStorePath,
                                _,
                            )) => ("STORED_CREDENTIAL", "CUSTOM"),
                            Some((ExternalSource::AccessToken, _)) => ("ACCESS_TOKEN", "CUSTOM"),
                            None => ("STORED_CREDENTIAL", "FILE"),
                        };
                    let mut value = serde_json::json!({"status":"ok", "credentialType":kind, "persistenceBackend":backend});
                    value.sort_all_objects();
                    return Ok(value.to_string());
                }
                "refresh" => {
                    cli::access_token_with_oauth(
                        env,
                        cli::Tier::Auth,
                        OAuthClient::new(self.transport.clone(), &self.token_url),
                        true,
                    )
                    .await?;
                }
                "login" => self.login(env, flags.contains_key("--no-browser")).await?,
                "logout" => self.remove(env, false).await?,
                "revoke" => self.remove(env, true).await?,
                _ => return Err("Unknown command".into()),
            }
            Ok("{\"status\":\"ok\"}".into())
        })
    }
}
impl<B: BrowserOpener> AuthHandler<B> {
    async fn login(&self, env: &EnvMap, no_browser: bool) -> Result<(), String> {
        let storage = FsafePrivateStorage::default();
        let (client_id, secret, auth_uri, redirects) = match config(env, &storage)? {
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
            .ok_or("Authentication failed")?;
        let host = redirect
            .host_str()
            .ok_or("Authentication failed")?
            .trim_matches(&['[', ']'][..])
            .to_owned();
        let state = generate_state_os().map_err(|_| "Authentication failed")?;
        let (verifier, challenge) = generate_pkce_os(32).map_err(|_| "Authentication failed")?;
        let server = CallbackServer::bind(
            host,
            redirect.port().ok_or("Authentication failed")?,
            redirect.path().to_owned(),
            state.expose_secret().to_owned(),
        )
        .await
        .map_err(|_| "Authentication failed")?;
        let scopes = scopes_for(GoogleProduct::Service, GoogleRole::Auth, None)
            .ok_or("Authentication failed")?;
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
        self.browser
            .present(url.as_str(), env, no_browser, &mut Progress, cancel.clone())
            .await
            .map_err(|_| "Authentication failed")?;
        let code = match server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(300),
                cancel.clone(),
            )
            .await
            .map_err(|_| "Authentication failed")?
        {
            CallbackResult::Code(code) => SecretString::new(code),
            CallbackResult::Error(_) => return Err("Authentication failed".into()),
        };
        let response = OAuthClient::new(self.transport.clone(), &self.token_url)
            .exchange_code(
                &client_id,
                &secret,
                &code,
                redirect.as_str(),
                &verifier.0,
                cancel.clone(),
            )
            .await
            .map_err(|_| "Authentication failed")?;
        if let Some(granted) = &response.scope {
            let actual: std::collections::BTreeSet<_> = granted.split_whitespace().collect();
            let expected: std::collections::BTreeSet<_> =
                scopes.iter().map(String::as_str).collect();
            if actual != expected {
                return Err("Authentication failed".into());
            }
        }
        let refresh = response
            .refresh_token
            .filter(|r| !r.is_empty())
            .ok_or("Authentication failed")?;
        let lifetime = response
            .expires_in
            .filter(|v| *v > 0)
            .ok_or("Authentication failed")?;
        if response.access_token.is_empty() {
            return Err("Authentication failed".into());
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| "Authentication failed")?
            .as_secs();
        let data = serde_json::to_vec(&serde_json::json!({"access_token": response.access_token.expose_secret(), "refresh_token": refresh.expose_secret(), "expires_at": now.saturating_add(lifetime)})).map_err(|_| "Authentication failed")?;
        let dir = directory(env)?;
        let guard = storage
            .lock_refresh(&dir.join("token.json"), cancel)
            .await
            .map_err(|_| "Authentication failed")?;
        guard.write(&data).map_err(|_| "Authentication failed")?;
        match storage.delete(&dir.join("token.revoked")) {
            Ok(()) | Err(StorageError::NotFound) => Ok(()),
            Err(_) => Err("Authentication failed".into()),
        }
    }
    async fn remove(&self, env: &EnvMap, revoke: bool) -> Result<(), String> {
        if env::explicit_credential(env, GoogleProduct::Service, None)
            .map_err(|_| "Authentication failed")?
            .is_some()
        {
            return Err("Cannot remove an externally supplied credential".into());
        }
        let dir = directory(env)?;
        let storage = FsafePrivateStorage::default();
        let path = dir.join("token.json");
        let cancel = CancellationToken::new();
        let guard = storage
            .lock_refresh(&path, cancel.clone())
            .await
            .map_err(|_| "Authentication failed")?;
        if revoke {
            let data = guard.read().map_err(|_| "Authentication failed")?;
            let doc: serde_json::Value =
                serde_json::from_slice(&data).map_err(|_| "Authentication failed")?;
            let token = doc
                .get("refresh_token")
                .or_else(|| doc.get("access_token"))
                .and_then(serde_json::Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or("Authentication failed")?;
            let response = self
                .transport
                .post_form(
                    TokenRequest {
                        url: self.revoke_url.clone(),
                        form: vec![("token".into(), token.into())],
                        accept_json: false,
                    },
                    cancel,
                )
                .await
                .map_err(|_| "Authentication failed")?;
            if !(200..300).contains(&response.status) {
                return Err("Authentication failed".into());
            }
        }
        storage
            .write(&dir.join("token.revoked"), b"revoked\n")
            .map_err(|_| "Authentication failed")?;
        match storage.delete(&path) {
            Ok(()) | Err(StorageError::NotFound) => Ok(()),
            Err(_) => Err("Authentication failed".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_oauth::OAuthError;
    use std::io::Write;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    struct FakeBrowser;
    impl BrowserOpener for FakeBrowser {
        fn present<'a>(
            &'a self,
            url: &'a str,
            _: &'a EnvMap,
            _: bool,
            _: &'a mut dyn ProgressWriter,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>> {
            Box::pin(async move {
                let state = url
                    .split('&')
                    .find_map(|p| p.strip_prefix("state="))
                    .unwrap();
                let port = url
                    .split("127.0.0.1%3A")
                    .nth(1)
                    .unwrap()
                    .split('%')
                    .next()
                    .unwrap();
                let mut stream = std::net::TcpStream::connect(format!("127.0.0.1:{port}")).unwrap();
                write!(
                    stream,
                    "GET /callback?state={state}&code=test-code HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
                )
                .unwrap();
                Ok(())
            })
        }
    }
    fn handler(server: &MockServer) -> AuthHandler<FakeBrowser> {
        AuthHandler {
            browser: FakeBrowser,
            transport: std::sync::Arc::new(noko_oauth::HttpxOAuthTransport::new()),
            token_url: format!("{}/token", server.uri()),
            revoke_url: format!("{}/revoke", server.uri()),
        }
    }
    fn env(home: &Path, port: u16) -> EnvMap {
        EnvMap::from([
            ("HOME".into(), home.to_str().unwrap().into()),
            (
                "NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_JSON".into(),
                format!(
                    r#"{{"installed":{{"client_id":"test-client","auth_uri":"https://accounts.google.com/o/oauth2/v2/auth","token_uri":"https://oauth2.googleapis.com/token","redirect_uris":["http://127.0.0.1:{port}/callback"]}}}}"#
                ),
            ),
        ])
    }
    async fn run(
        handler: &AuthHandler<FakeBrowser>,
        env: &EnvMap,
        action: &str,
    ) -> noko_tool_kit::RunResult {
        cli::run_with_env(
            &["auth".into(), action.into()],
            env,
            cli::Tier::Auth,
            handler,
        )
        .await
    }
    #[tokio::test]
    async fn every_auth_and_oauth_command_reaches_the_concrete_handler() {
        let server = MockServer::start().await;
        let handler = handler(&server);
        let tmp = tempfile::tempdir().unwrap();
        let env = EnvMap::from([
            ("HOME".into(), tmp.path().to_str().unwrap().into()),
            (
                "NOKO_GOOGLE_SERVICE_ACCESS_TOKEN".into(),
                "synthetic-token".into(),
            ),
        ]);
        for prefix in ["auth", "oauth"] {
            for action in ["status", "login", "refresh", "logout", "revoke"] {
                let result = cli::run_with_env(
                    &[prefix.into(), action.into()],
                    &env,
                    cli::Tier::Auth,
                    &handler,
                )
                .await;
                let error = String::from_utf8_lossy(&result.stderr);
                assert_ne!(result.exit_code, 5, "{prefix} {action}: {error}");
                assert!(
                    !error.contains("not yet available"),
                    "{prefix} {action}: {error}"
                );
            }
        }
    }
    #[tokio::test]
    async fn login_status_refresh_and_revoke_use_mock_and_hide_secrets() {
        let server = MockServer::start().await;
        Mock::given(method("POST")).and(path("/token")).respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"access_token":"secret-access", "refresh_token":"secret-refresh", "expires_in":3600, "token_type":"Bearer"}))).expect(2).mount(&server).await;
        Mock::given(method("POST"))
            .and(path("/revoke"))
            .respond_with(ResponseTemplate::new(200))
            .expect(1)
            .mount(&server)
            .await;
        let tmp = tempfile::tempdir().unwrap();
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let env = env(tmp.path(), port);
        let handler = handler(&server);
        for action in ["login", "status", "refresh", "revoke"] {
            let result = run(&handler, &env, action).await;
            assert_eq!(
                result.exit_code,
                0,
                "{action}: {}",
                String::from_utf8_lossy(&result.stderr)
            );
            let output = format!(
                "{}{}",
                String::from_utf8_lossy(&result.stdout),
                String::from_utf8_lossy(&result.stderr)
            );
            assert!(!output.contains("secret-access") && !output.contains("secret-refresh"));
        }
        assert_ne!(run(&handler, &env, "status").await.exit_code, 0);
    }
    #[tokio::test]
    async fn status_identifies_service_account_and_stored_credentials_without_secrets() {
        let server = MockServer::start().await;
        Mock::given(method("POST")).and(path("/token")).respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"access_token":"synthetic-service-token", "expires_in":3600, "token_type":"Bearer"}))
        ).expect(1).mount(&server).await;
        let tmp = tempfile::tempdir().unwrap();
        let handler = handler(&server);
        let mut environment = env(tmp.path(), 12345);
        let key = include_str!(
            "../../../crates/sdk/noko-google-auth/tests/fixtures/rs256-test-pkcs8.pem"
        );
        environment.insert(
            "NOKO_GOOGLE_SERVICE_SERVICE_ACCOUNT_JSON".into(),
            serde_json::json!({"client_email":"synthetic@example.invalid", "private_key":key})
                .to_string(),
        );
        let result = run(&handler, &environment, "status").await;
        assert_eq!(
            result.exit_code,
            0,
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let output = String::from_utf8(result.stdout).unwrap();
        let value: serde_json::Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["credentialType"], "SERVICE_ACCOUNT");
        assert_eq!(value["persistenceBackend"], "CUSTOM");
        assert!(!output.contains("synthetic-service-token") && !output.contains("PRIVATE KEY"));
        environment.remove("NOKO_GOOGLE_SERVICE_SERVICE_ACCOUNT_JSON");
        let storage = FsafePrivateStorage::default();
        storage
            .write(
                &directory(&environment).unwrap().join("token.json"),
                br#"{"access_token":"synthetic-stored-token","expires_at":9999999999}"#,
            )
            .unwrap();
        let result = run(&handler, &environment, "status").await;
        assert_eq!(result.exit_code, 0);
        let output = String::from_utf8(result.stdout).unwrap();
        let value: serde_json::Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["credentialType"], "STORED_CREDENTIAL");
        assert_eq!(value["persistenceBackend"], "FILE");
        assert!(!output.contains("synthetic-stored-token"));
    }

    #[tokio::test]
    async fn logout_removes_stored_token_and_rejects_external_credentials() {
        let server = MockServer::start().await;
        let handler = handler(&server);
        let tmp = tempfile::tempdir().unwrap();
        let mut env = env(tmp.path(), 12345);
        let storage = FsafePrivateStorage::default();
        let dir = directory(&env).unwrap();
        storage
            .write(
                &dir.join("token.json"),
                br#"{"access_token":"secret-access","expires_at":9999999999}"#,
            )
            .unwrap();
        assert_eq!(run(&handler, &env, "logout").await.exit_code, 0);
        assert!(!storage.exists(&dir.join("token.json")).unwrap());
        env.insert(
            "NOKO_GOOGLE_SERVICE_ACCESS_TOKEN".into(),
            "secret-access".into(),
        );
        let result = run(&handler, &env, "logout").await;
        assert_ne!(result.exit_code, 0);
        assert!(!String::from_utf8_lossy(&result.stderr).contains("secret-access"));
    }
}
