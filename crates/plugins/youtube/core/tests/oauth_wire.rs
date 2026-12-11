use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, TokenRequest, TokenResponse};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, header, method, path},
};

struct LoopbackTransport {
    url: String,
    inner: HttpxOAuthTransport,
}
impl LoopbackTransport {
    fn new(url: String) -> Self {
        let parsed = url::Url::parse(&url).unwrap();
        assert_eq!(parsed.scheme(), "http");
        assert_eq!(parsed.host_str(), Some("127.0.0.1"));
        Self {
            url,
            inner: HttpxOAuthTransport::new(),
        }
    }
}
impl HttpTransport for LoopbackTransport {
    fn post_form<'a>(
        &'a self,
        mut request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        assert_eq!(request.url, "https://oauth2.googleapis.com/token");
        request.url.clone_from(&self.url);
        self.inner.post_form(request, cancel)
    }
}
#[tokio::test]
async fn refresh_sends_encoded_credentials_and_returns_provider_response() {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/token"))
        .and(header("content-type", "application/x-www-form-urlencoded"))
        .and(header("accept", "application/json"))
        .and(body_string("client_id=id%20%2B%2F%26&client_secret=secret%20%2B%2F%26&grant_type=refresh_token&refresh_token=refresh%20%2B%2F%26"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(r#"{"access_token":"synthetic","expires_in":3600}"#, "application/json"))
        .expect(1).mount(&server).await;
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let response = noko_plugin_youtube_core::oauth::refresh(
        &transport,
        "id +/&",
        "secret +/&",
        "refresh +/&",
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 200);
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&response.body).unwrap()["access_token"],
        "synthetic"
    );
}
#[tokio::test]
async fn refresh_refuses_redirect_and_bounds_response() {
    for response in [
        ResponseTemplate::new(302).insert_header("Location", "/target"),
        ResponseTemplate::new(200).set_body_raw("x".repeat(1_048_577), "text/plain"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/token"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
        let error = noko_plugin_youtube_core::oauth::refresh(
            &transport,
            "id",
            "synthetic-secret",
            "synthetic-refresh",
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
        assert!(matches!(
            error,
            OAuthError::RedirectRefused | OAuthError::ResponseTooLarge
        ));
        assert!(!format!("{error:?}").contains("synthetic-secret"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn invalid_grant_is_returned_with_redacted_debug_and_no_optional_secret() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .and(body_string(
            "client_id=id&grant_type=refresh_token&refresh_token=synthetic-refresh",
        ))
        .respond_with(ResponseTemplate::new(400).set_body_raw(
            r#"{"error":"invalid_grant","error_description":"synthetic-refresh"}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let response = noko_plugin_youtube_core::oauth::refresh(
        &transport,
        "id",
        "",
        "synthetic-refresh",
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 400);
    assert!(!format!("{response:?}").contains("synthetic-refresh"));
}

struct NoBrowser;
impl noko_oauth::BrowserOpener for NoBrowser {
    fn present<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_tool_kit::EnvMap,
        _: bool,
        _: &'a mut dyn noko_tool_kit::ProgressWriter,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>> {
        Box::pin(async { Err(OAuthError::BrowserUnavailable) })
    }
}
struct SilentProgress;
impl noko_tool_kit::ProgressWriter for SilentProgress {
    fn write_progress(&self, _: &str) {}
}

#[tokio::test]
async fn auth_status_refresh_and_logout_use_private_store() {
    use noko_plugin_youtube_core::{
        YouTubeScope,
        auth::{AuthOptions, dispatch},
        store::TokenStore,
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"access_token":"new-synthetic","expires_in":3600}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let temp = tempfile::tempdir().unwrap();
    let dir = std::fs::canonicalize(temp.path()).unwrap().join("auth");
    let store = TokenStore::new(dir);
    store
        .write(br#"{"access_token":"old-synthetic","refresh_token":"refresh-synthetic"}"#)
        .unwrap();
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let env = noko_tool_kit::EnvMap::new();
    let mut progress = SilentProgress;
    for command in ["status", "refresh", "logout"] {
        let options = AuthOptions {
            store: &store,
            readonly_only: false,
            client_id: "id",
            client_secret: "",
            browser: &NoBrowser,
            transport: &transport,
            clock: &noko_clock::SystemClock,
            env: &env,
            progress: &mut progress,
            scope: YouTubeScope::Readonly,
            no_open: true,
            timeout: std::time::Duration::from_secs(1),
        };
        assert!(
            dispatch(command, options, CancellationToken::new())
                .await
                .is_ok()
        );
        if command == "refresh" {
            let data: serde_json::Value = serde_json::from_slice(&store.read().unwrap()).unwrap();
            assert_eq!(data["access_token"], "new-synthetic");
            assert_eq!(data["refresh_token"], "refresh-synthetic");
            assert!(data["expires_at"].as_str().unwrap().ends_with('Z'));
        }
    }
    assert!(!store.path().exists());
}

struct CallbackBrowser;
impl noko_oauth::BrowserOpener for CallbackBrowser {
    fn present<'a>(
        &'a self,
        address: &'a str,
        _: &'a noko_tool_kit::EnvMap,
        _: bool,
        _: &'a mut dyn noko_tool_kit::ProgressWriter,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>> {
        Box::pin(async move {
            let url = url::Url::parse(address).unwrap();
            let pairs: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
            assert_eq!(pairs["code_challenge_method"], "S256");
            let redirect = url::Url::parse(&pairs["redirect_uri"]).unwrap();
            let state = pairs["state"].clone();
            tokio::spawn(async move {
                use tokio::io::AsyncWriteExt;
                let mut socket =
                    tokio::net::TcpStream::connect(("127.0.0.1", redirect.port().unwrap()))
                        .await
                        .unwrap();
                socket.write_all(format!("GET /callback?code=synthetic-code&state={state} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes()).await.unwrap();
                let mut response = Vec::new();
                use tokio::io::AsyncReadExt;
                let _ = socket.read_to_end(&mut response).await;
            });
            Ok(())
        })
    }
}

#[tokio::test]
async fn auth_login_uses_injected_browser_and_saves_credentials() {
    use noko_plugin_youtube_core::{
        YouTubeScope,
        auth::{AuthOptions, dispatch},
        store::TokenStore,
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"access_token":"synthetic","refresh_token":"synthetic-refresh","expires_in":3600}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let temp = tempfile::tempdir().unwrap();
    let store = TokenStore::new(std::fs::canonicalize(temp.path()).unwrap().join("auth"));
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let env = noko_tool_kit::EnvMap::new();
    let mut progress = SilentProgress;
    let options = AuthOptions {
        store: &store,
        readonly_only: false,
        client_id: "id",
        client_secret: "",
        browser: &CallbackBrowser,
        transport: &transport,
        clock: &noko_clock::SystemClock,
        env: &env,
        progress: &mut progress,
        scope: YouTubeScope::Readonly,
        no_open: false,
        timeout: std::time::Duration::from_secs(3),
    };
    assert!(
        dispatch("login", options, CancellationToken::new())
            .await
            .is_ok()
    );
    let data: serde_json::Value = serde_json::from_slice(&store.read().unwrap()).unwrap();
    assert_eq!(data["refresh_token"], "synthetic-refresh");
}

#[tokio::test]
async fn expired_legacy_token_refresh_is_single_flight() {
    use noko_plugin_youtube_core::{
        auth::{TokenResolver, access_token_with_refresh},
        refresh::TokenCache,
        store::TokenStore,
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/token"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"access_token":"fresh-synthetic","expires_in":3600}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let temp = tempfile::tempdir().unwrap();
    let store = TokenStore::new(std::fs::canonicalize(temp.path()).unwrap().join("auth"));
    store.write(br#"{"access_token":"expired-synthetic","refresh_token":"refresh-synthetic","expires_at":0}"#).unwrap();
    let transport = LoopbackTransport::new(format!("{}/token", server.uri()));
    let cache = TokenCache::default();
    let resolver = || TokenResolver {
        cache: &cache,
        store: &store,
        readonly_only: false,
        transport: &transport,
        client_id: "id",
        client_secret: "",
    };
    let (first, second) = tokio::join!(
        access_token_with_refresh(resolver(), None, None, CancellationToken::new()),
        access_token_with_refresh(resolver(), None, None, CancellationToken::new())
    );
    assert_eq!(first.unwrap(), "fresh-synthetic");
    assert_eq!(second.unwrap(), "fresh-synthetic");
    let saved: serde_json::Value = serde_json::from_slice(&store.read().unwrap()).unwrap();
    assert!(saved["expires_at"].is_string());
}

#[tokio::test]
async fn reader_status_requires_only_readonly_scope() {
    use noko_plugin_youtube_core::{
        YouTubeScope,
        auth::{AuthOptions, dispatch},
        store::TokenStore,
    };
    let temp = tempfile::tempdir().unwrap();
    let store = TokenStore::new(std::fs::canonicalize(temp.path()).unwrap().join("auth"));
    let transport = LoopbackTransport::new("http://127.0.0.1:1/token".into());
    let env = noko_tool_kit::EnvMap::new();
    let mut progress = SilentProgress;
    for (scope, accepted) in [
        (None, false),
        (
            Some("https://www.googleapis.com/auth/youtube.force-ssl"),
            false,
        ),
        (
            Some("https://www.googleapis.com/auth/youtube.readonly"),
            true,
        ),
    ] {
        let mut token = serde_json::json!({"access_token":"synthetic"});
        if let Some(scope) = scope {
            token["scope"] = scope.into();
        }
        store.write(&serde_json::to_vec(&token).unwrap()).unwrap();
        let options = AuthOptions {
            store: &store,
            readonly_only: true,
            client_id: "synthetic",
            client_secret: "",
            browser: &NoBrowser,
            transport: &transport,
            clock: &noko_clock::SystemClock,
            env: &env,
            progress: &mut progress,
            scope: YouTubeScope::Readonly,
            no_open: true,
            timeout: std::time::Duration::from_secs(1),
        };
        assert_eq!(
            dispatch("status", options, CancellationToken::new())
                .await
                .is_ok(),
            accepted
        );
    }
}
