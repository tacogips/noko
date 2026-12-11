//! Explicit environment configuration and token persistence.
use crate::{Secret, ValidationError};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

mod file_store;
pub mod oauth;
pub use file_store::FileTokenStore;

/// Values are supplied by the application; the library never reads process environment.
pub struct AuthConfig {
    pub client_id: Option<String>,
    pub client_secret: Option<Secret>,
    pub access_token: Option<Secret>,
    pub api_base_url: url::Url,
    pub callback_port: u16,
}

impl AuthConfig {
    pub fn from_env(env: &EnvMap) -> Result<Self, ValidationError> {
        let get = |suffix: &str| {
            env.get(&format!("WRIKE_{suffix}"))
                .or_else(|| env.get(&format!("WRIKE_GATEWAY_{suffix}")))
        };
        let raw_url = get("API_BASE_URL").map_or("https://www.wrike.com/api/v4", String::as_str);
        let api_base_url = noko_httpx::validate_endpoint(raw_url).map_err(|_| ValidationError)?;
        if !valid_base_url(&api_base_url) {
            return Err(ValidationError);
        }
        let callback_port = get("OAUTH_CALLBACK_PORT")
            .map_or(Ok(0), |s| s.parse::<u16>().map_err(|_| ValidationError))?;
        Ok(Self {
            client_id: get("API_CLIENT_ID").cloned(),
            client_secret: get("API_CLIENT_SECRET").cloned().map(Secret::new),
            access_token: get("ACCESS_TOKEN").cloned().map(Secret::new),
            api_base_url,
            callback_port,
        })
    }
}

pub(crate) fn valid_base_url(url: &url::Url) -> bool {
    valid_origin(url)
        && url.path().trim_end_matches('/') == "/api/v4"
        && url.query().is_none()
        && url.fragment().is_none()
}

pub(crate) fn valid_origin(url: &url::Url) -> bool {
    noko_httpx::validate_endpoint(url.as_str()).is_ok()
}

/// Delegates to the foundation client, which sends secrets via stdin and enforces
/// its default 15-second deadline and 1 MiB output limit.
pub struct TokenStore<'a> {
    client: &'a noko_kinko::KinkoClient,
}
impl<'a> TokenStore<'a> {
    pub fn new(client: &'a noko_kinko::KinkoClient) -> Self {
        Self { client }
    }
    pub async fn get(
        &self,
        key: &str,
        cancel: CancellationToken,
    ) -> Result<Secret, noko_kinko::KinkoError> {
        self.client.get(key, cancel).await.map(Secret::new)
    }
    pub async fn set(
        &self,
        key: &str,
        token: &Secret,
        cancel: CancellationToken,
    ) -> Result<(), noko_kinko::KinkoError> {
        self.client.set_key(key, token.expose(), cancel).await
    }
    pub async fn delete(
        &self,
        key: &str,
        cancel: CancellationToken,
    ) -> Result<(), noko_kinko::KinkoError> {
        self.client.delete(key, cancel).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_invalid_base_and_accepts_explicit_environment() {
        let mut env = EnvMap::new();
        assert!(AuthConfig::from_env(&env).is_ok());
        env.insert(
            "WRIKE_GATEWAY_API_BASE_URL".into(),
            "http://example.test/api/v4".into(),
        );
        assert!(AuthConfig::from_env(&env).is_err());
        env.insert(
            "WRIKE_GATEWAY_API_BASE_URL".into(),
            "https://app-eu.wrike.com/api/v4".into(),
        );
        env.insert("WRIKE_GATEWAY_OAUTH_CALLBACK_PORT".into(), "1234".into());
        assert_eq!(
            AuthConfig::from_env(&env).map(|c| c.callback_port),
            Ok(1234)
        );
    }

    #[test]
    fn canonical_environment_wins_and_legacy_remains_supported() {
        let mut env = EnvMap::from([
            ("WRIKE_GATEWAY_API_CLIENT_ID".into(), "legacy".into()),
            ("WRIKE_GATEWAY_ACCESS_TOKEN".into(), "old".into()),
            ("WRIKE_GATEWAY_OAUTH_CALLBACK_PORT".into(), "1234".into()),
        ]);
        let legacy = AuthConfig::from_env(&env).unwrap();
        assert_eq!(legacy.client_id.as_deref(), Some("legacy"));
        assert_eq!(legacy.access_token.unwrap().expose(), "old");
        env.insert("WRIKE_API_CLIENT_ID".into(), "canonical".into());
        env.insert("WRIKE_ACCESS_TOKEN".into(), "new".into());
        env.insert("WRIKE_OAUTH_CALLBACK_PORT".into(), "4321".into());
        let config = AuthConfig::from_env(&env).unwrap();
        assert_eq!(config.client_id.as_deref(), Some("canonical"));
        assert_eq!(config.access_token.unwrap().expose(), "new");
        assert_eq!(config.callback_port, 4321);
    }

    #[test]
    fn base_url_accepts_https_and_loopback_ip_http_only() {
        for (value, valid) in [
            ("https://example.test:8443/api/v4", true),
            ("http://127.0.0.1:8080/api/v4", true),
            ("http://[::1]:8080/api/v4", true),
            ("http://localhost/api/v4", false),
            ("http://192.0.2.1/api/v4", false),
            ("https://user@example.test/api/v4", false),
            ("https://@example.test/api/v4", false),
            ("https://example.test/api/v4?key=value", false),
            ("https://example.test/api/v4#fragment", false),
            ("http://2130706433/api/v4", false),
            ("http://0x7f.1/api/v4", false),
        ] {
            let env = EnvMap::from([("WRIKE_API_BASE_URL".into(), value.into())]);
            assert_eq!(AuthConfig::from_env(&env).is_ok(), valid, "{value}");
        }
    }
}
