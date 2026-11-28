//! Explicit environment configuration and token persistence.
use crate::{Secret, ValidationError};
use noko_tool_kit::EnvMap;
use tokio_util::sync::CancellationToken;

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
        let raw_url = env
            .get("WRIKE_GATEWAY_API_BASE_URL")
            .map_or("https://www.wrike.com/api/v4", String::as_str);
        let api_base_url = url::Url::parse(raw_url).map_err(|_| ValidationError)?;
        if api_base_url.scheme() != "https"
            || api_base_url.port_or_known_default() != Some(443)
            || !api_base_url
                .host_str()
                .is_some_and(|host| super::ALLOWED_HOSTS.contains(&host))
            || !api_base_url.username().is_empty()
            || api_base_url.password().is_some()
            || api_base_url.path().trim_end_matches('/') != "/api/v4"
            || api_base_url.query().is_some()
            || api_base_url.fragment().is_some()
        {
            return Err(ValidationError);
        }
        let callback_port = env
            .get("WRIKE_GATEWAY_OAUTH_CALLBACK_PORT")
            .map_or(Ok(0), |s| s.parse::<u16>().map_err(|_| ValidationError))?;
        Ok(Self {
            client_id: env.get("WRIKE_GATEWAY_API_CLIENT_ID").cloned(),
            client_secret: env
                .get("WRIKE_GATEWAY_API_CLIENT_SECRET")
                .cloned()
                .map(Secret::new),
            access_token: env
                .get("WRIKE_GATEWAY_ACCESS_TOKEN")
                .cloned()
                .map(Secret::new),
            api_base_url,
            callback_port,
        })
    }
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
            "https://www.wrike.com:8443/api/v4".into(),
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
}
