//! OAuth authorization code flow with a single-use loopback callback.
use super::{AuthConfig, FileTokenStore};
use crate::{
    Secret,
    transport::{Transport, TransportError},
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::Bytes;
use http::Request;
use ring::{
    digest,
    rand::{SecureRandom, SystemRandom},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time::{Duration, timeout},
};
use tokio_util::sync::CancellationToken;

/// Opens the authorization URL in a browser supplied by the application.
pub trait Opener {
    /// Open the given URL; errors must not include credentials.
    fn open(&self, url: &url::Url) -> Result<(), OAuthError>;
}

/// Errors intentionally omit callback, token, and response contents.
#[derive(Debug, thiserror::Error)]
pub enum OAuthError {
    #[error("invalid OAuth configuration")]
    Configuration,
    #[error("OAuth callback failed")]
    Callback,
    #[error("OAuth authorization denied")]
    Denied,
    #[error("OAuth state mismatch")]
    StateMismatch,
    #[error("OAuth token exchange failed")]
    Exchange,
    #[error("OAuth token storage failed")]
    Storage,
    #[error("browser opening failed")]
    Browser,
}

/// Authorize using an IPv4 loopback callback and store the returned token record.
pub async fn authorize(
    config: &AuthConfig,
    store: &FileTokenStore,
    opener: &dyn Opener,
) -> Result<(), OAuthError> {
    authorize_with_route(config, store, opener, Ok).await
}

async fn authorize_with_route(
    config: &AuthConfig,
    store: &FileTokenStore,
    opener: &dyn Opener,
    route: impl Fn(Request<Bytes>) -> Result<Request<Bytes>, TransportError>,
) -> Result<(), OAuthError> {
    let client_id = config
        .client_id
        .as_deref()
        .filter(|s| !s.is_empty())
        .ok_or(OAuthError::Configuration)?;
    let origin = &config.api_base_url;
    if !super::valid_base_url(origin) {
        return Err(OAuthError::Configuration);
    }
    let random = SystemRandom::new();
    let mut verifier_bytes = [0u8; 32];
    let mut state_bytes = [0u8; 32];
    random
        .fill(&mut verifier_bytes)
        .map_err(|_| OAuthError::Configuration)?;
    random
        .fill(&mut state_bytes)
        .map_err(|_| OAuthError::Configuration)?;
    let verifier = zeroize::Zeroizing::new(URL_SAFE_NO_PAD.encode(verifier_bytes));
    let state = URL_SAFE_NO_PAD.encode(state_bytes);
    let challenge = URL_SAFE_NO_PAD.encode(digest::digest(&digest::SHA256, verifier.as_bytes()));
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, config.callback_port))
        .await
        .map_err(|_| OAuthError::Callback)?;
    let callback = format!(
        "http://127.0.0.1:{}/callback",
        listener
            .local_addr()
            .map_err(|_| OAuthError::Callback)?
            .port()
    );
    let mut auth_url = origin
        .join("/oauth2/authorize/v4")
        .map_err(|_| OAuthError::Configuration)?;
    auth_url
        .query_pairs_mut()
        .append_pair("client_id", client_id)
        .append_pair("response_type", "code")
        .append_pair("redirect_uri", &callback)
        .append_pair("state", &state)
        .append_pair("code_challenge", &challenge)
        .append_pair("code_challenge_method", "S256");
    opener.open(&auth_url)?;
    let (mut stream, _) = timeout(Duration::from_secs(120), listener.accept())
        .await
        .map_err(|_| OAuthError::Callback)?
        .map_err(|_| OAuthError::Callback)?;
    // Drop the listener before processing the first request: no second callback can resume this flow.
    drop(listener);
    let mut buf = [0u8; 8192];
    let n = timeout(Duration::from_secs(10), async {
        let mut used = 0;
        loop {
            if used == buf.len() {
                return Err(OAuthError::Callback);
            }
            let count = stream
                .read(&mut buf[used..])
                .await
                .map_err(|_| OAuthError::Callback)?;
            if count == 0 {
                return Err(OAuthError::Callback);
            }
            used += count;
            if buf[..used].windows(4).any(|part| part == b"\r\n\r\n") {
                return Ok(used);
            }
        }
    })
    .await
    .map_err(|_| OAuthError::Callback)??;
    let request = std::str::from_utf8(&buf[..n]).map_err(|_| OAuthError::Callback)?;
    let target = request
        .lines()
        .next()
        .and_then(|line| line.strip_prefix("GET "))
        .and_then(|line| line.split_once(' '))
        .map(|(target, _)| target)
        .ok_or(OAuthError::Callback)?;
    let url =
        url::Url::parse(&format!("http://127.0.0.1{target}")).map_err(|_| OAuthError::Callback)?;
    let pairs: Vec<_> = url.query_pairs().collect();
    let states: Vec<_> = pairs.iter().filter(|(k, _)| k == "state").collect();
    let codes: Vec<_> = pairs.iter().filter(|(k, _)| k == "code").collect();
    let state_valid = url.path() == "/callback" && states.len() == 1 && states[0].1 == state;
    let denied = state_valid
        && pairs.iter().filter(|(k, _)| k == "error").count() == 1
        && pairs
            .iter()
            .any(|(k, v)| k == "error" && v == "access_denied")
        && codes.is_empty();
    let valid = state_valid && codes.len() == 1 && !codes[0].1.is_empty();
    let response = if valid {
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    } else {
        "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    };
    let _ = stream.write_all(response.as_bytes()).await;
    if denied {
        return Err(OAuthError::Denied);
    }
    if !valid {
        return Err(OAuthError::StateMismatch);
    }
    let mut form = url::form_urlencoded::Serializer::new(String::new());
    form.append_pair("grant_type", "authorization_code")
        .append_pair("client_id", client_id)
        .append_pair("code", &codes[0].1)
        .append_pair("redirect_uri", &callback)
        .append_pair("code_verifier", &verifier);
    if let Some(secret) = &config.client_secret {
        form.append_pair("client_secret", secret.expose());
    }
    let endpoint = origin
        .join("/oauth2/token")
        .map_err(|_| OAuthError::Configuration)?;
    let request = Request::post(endpoint.as_str())
        .header(
            http::header::CONTENT_TYPE,
            "application/x-www-form-urlencoded",
        )
        .body(Bytes::from(form.finish()))
        .map_err(|_| OAuthError::Exchange)?;
    let response = Transport::new()
        .send_with_route(request, &CancellationToken::new(), false, route)
        .await
        .map_err(|_| OAuthError::Exchange)?;
    if !response.status.is_success() {
        return Err(OAuthError::Exchange);
    }
    let token: serde_json::Value =
        serde_json::from_slice(&response.body).map_err(|_| OAuthError::Exchange)?;
    if !token
        .get("access_token")
        .and_then(|v| v.as_str())
        .is_some_and(|s| !s.is_empty())
    {
        return Err(OAuthError::Exchange);
    }
    let record = String::from_utf8(response.body).map_err(|_| OAuthError::Exchange)?;
    store
        .save(&Secret::new(record))
        .map_err(|_| OAuthError::Storage)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    use tokio::net::TcpStream;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    struct CallbackOpener {
        mismatch: bool,
        denied: bool,
        second_refused: Arc<Mutex<bool>>,
        expected_host: String,
    }
    impl Opener for CallbackOpener {
        fn open(&self, url: &url::Url) -> Result<(), OAuthError> {
            assert_eq!(url.path(), "/oauth2/authorize/v4");
            assert_eq!(url.host_str(), Some(self.expected_host.as_str()));
            let params: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
            assert_eq!(params["code_challenge_method"], "S256");
            let callback = url::Url::parse(&params["redirect_uri"]).unwrap();
            let state = if self.mismatch {
                "incorrect".to_owned()
            } else {
                params["state"].clone()
            };
            let refused = self.second_refused.clone();
            let self_denied = self.denied;
            tokio::spawn(async move {
                let address = format!("127.0.0.1:{}", callback.port().unwrap());
                let mut stream = TcpStream::connect(&address).await.unwrap();
                let query = if self_denied {
                    "error=access_denied"
                } else {
                    "code=synthetic-code"
                };
                stream
                    .write_all(format!("GET /callback?{query}&state=").as_bytes())
                    .await
                    .unwrap();
                tokio::time::sleep(Duration::from_millis(20)).await;
                stream
                    .write_all(format!("{state} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").as_bytes())
                    .await
                    .unwrap();
                let mut buf = [0; 256];
                let _ = stream.read(&mut buf).await.unwrap();
                *refused.lock().unwrap() = TcpStream::connect(&address).await.is_err();
            });
            Ok(())
        }
    }

    #[tokio::test]
    async fn success_saves_token_and_refuses_second_callback() {
        let server = MockServer::start().await;
        Mock::given(method("POST")).and(path("/oauth2/token"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"access_token":"synthetic-token", "refresh_token":"synthetic-refresh"})))
            .expect(1).mount(&server).await;
        let dir = tempfile::tempdir().unwrap();
        let mut config = AuthConfig::from_env(&Default::default()).unwrap();
        config.client_id = Some("synthetic-client".into());
        let store = FileTokenStore::new(
            std::fs::canonicalize(dir.path()).unwrap().join("tokens"),
            &config.api_base_url,
            "synthetic-client",
        )
        .unwrap();
        let refused = Arc::new(Mutex::new(false));
        let opener = CallbackOpener {
            mismatch: false,
            denied: false,
            second_refused: refused.clone(),
            expected_host: config.api_base_url.host_str().unwrap().to_owned(),
        };
        let mock_origin = server.uri();
        authorize_with_route(&config, &store, &opener, |mut request| {
            *request.uri_mut() = format!("{mock_origin}/oauth2/token").parse().unwrap();
            Ok(request)
        })
        .await
        .unwrap();
        assert!(store.load().unwrap().expose().contains("synthetic-token"));
        assert!(*refused.lock().unwrap());
        let requests = server.received_requests().await.unwrap();
        let body = std::str::from_utf8(&requests[0].body).unwrap();
        assert!(body.contains("code_verifier="));
    }

    #[tokio::test]
    async fn rejects_state_mismatch_without_exchange() {
        let dir = tempfile::tempdir().unwrap();
        let mut config = AuthConfig::from_env(&Default::default()).unwrap();
        config.client_id = Some("synthetic-client".into());
        let store = FileTokenStore::new(
            std::fs::canonicalize(dir.path()).unwrap().join("tokens"),
            &config.api_base_url,
            "synthetic-client",
        )
        .unwrap();
        let opener = CallbackOpener {
            mismatch: true,
            denied: false,
            second_refused: Arc::new(Mutex::new(false)),
            expected_host: config.api_base_url.host_str().unwrap().to_owned(),
        };
        assert!(matches!(
            authorize_with_route(&config, &store, &opener, |_| panic!(
                "exchange must not run"
            ))
            .await,
            Err(OAuthError::StateMismatch)
        ));
        assert!(!store.status().unwrap());
    }
    #[tokio::test]
    async fn access_denied_is_reported_without_exchange() {
        let dir = tempfile::tempdir().unwrap();
        let mut config = AuthConfig::from_env(&Default::default()).unwrap();
        config.client_id = Some("synthetic-client".into());
        let store =
            FileTokenStore::new(dir.path(), &config.api_base_url, "synthetic-client").unwrap();
        let opener = CallbackOpener {
            mismatch: false,
            denied: true,
            second_refused: Arc::new(Mutex::new(false)),
            expected_host: config.api_base_url.host_str().unwrap().to_owned(),
        };
        assert!(matches!(
            authorize_with_route(&config, &store, &opener, |_| panic!(
                "exchange must not run"
            ))
            .await,
            Err(OAuthError::Denied)
        ));
        assert!(!store.status().unwrap());
    }
}
