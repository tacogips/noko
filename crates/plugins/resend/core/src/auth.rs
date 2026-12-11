//! Credentials are resolved only from the caller's environment snapshot.
use std::collections::BTreeMap;

pub type EnvMap = BTreeMap<String, String>;

/// Select explicit credentials before an environment credential. A caller may
/// consult kinko only when this returns `None` and kinko is enabled.
#[must_use]
pub fn environment_key<'a>(
    explicit: Option<&'a str>,
    env: &'a EnvMap,
    env_name: Option<&str>,
) -> Option<&'a str> {
    explicit.filter(|s| !s.is_empty()).or_else(|| {
        env.get(env_name.unwrap_or("RESEND_API_KEY"))
            .map(String::as_str)
            .filter(|s| !s.is_empty())
    })
}

/// The API base URL. An override must be `https`, or `http` on a loopback
/// IP address (local mocks); anything else returns `None` so the bearer key
/// is never sent in cleartext to a remote host.
#[must_use]
pub fn base_url(env: &EnvMap) -> Option<&str> {
    let value = env
        .get("RESEND_BASE_URL")
        .map_or("https://api.resend.com", String::as_str);
    noko_httpx::validate_endpoint(value).ok()?;
    Some(value)
}

/// A credential that never exposes its contents through formatting.
pub struct ApiKey(String);

impl Drop for ApiKey {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.0);
    }
}

impl ApiKey {
    #[must_use]
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for ApiKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ApiKey([REDACTED])")
    }
}

#[derive(Debug, thiserror::Error)]
pub enum CredentialError {
    #[error("Resend API key is unavailable")]
    Unavailable,
    #[error("credential lookup failed")]
    Lookup,
}

/// Resolve an explicit or environment key before consulting the injected kinko client.
pub async fn resolve_key(
    explicit: Option<&str>,
    env: &EnvMap,
    env_name: Option<&str>,
    no_kinko: bool,
    kinko: Option<&noko_kinko::KinkoClient>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<ApiKey, CredentialError> {
    if let Some(key) = environment_key(explicit, env, env_name) {
        return Ok(ApiKey(key.to_owned()));
    }
    if no_kinko {
        return Err(CredentialError::Unavailable);
    }
    let client = kinko.ok_or(CredentialError::Unavailable)?;
    let key = client
        .get("RESEND_API_KEY", cancel)
        .await
        .map_err(|_| CredentialError::Lookup)?;
    if key.is_empty() {
        return Err(CredentialError::Unavailable);
    }
    Ok(ApiKey(key))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn base_url_requires_https_or_loopback_http() {
        let with = |v: &str| EnvMap::from([("RESEND_BASE_URL".to_owned(), v.to_owned())]);
        assert_eq!(base_url(&EnvMap::new()), Some("https://api.resend.com"));
        assert!(base_url(&with("https://mock.example.test")).is_some());
        assert!(base_url(&with("http://127.0.0.1:8080")).is_some());
        assert!(base_url(&with("http://[::1]:8080")).is_some());
        // D-P11-LOOPBACK-SPELLING: numeric and hexadecimal spellings are not canonical.
        for bad in [
            "http://2130706433:8080",
            "http://0x7f.1:8080",
            "http://api.resend.com",
            "http://localhost.evil.test",
            "http://localhost:8080",
            "ftp://127.0.0.1",
            "https://user:pw@api.resend.com",
            "https://@api.resend.com",
            "https://api.resend.com?x=1",
            "https://api.resend.com#fragment",
            "not a url",
        ] {
            assert!(base_url(&with(bad)).is_none(), "{bad}");
        }
    }
    #[tokio::test]
    async fn precedence_and_secret_debug() {
        let mut env = EnvMap::new();
        env.insert("RESEND_API_KEY".into(), "environment-secret".into());
        env.insert("OTHER".into(), "alternate-secret".into());
        let cancel = tokio_util::sync::CancellationToken::new();
        let key = resolve_key(
            Some("explicit-secret"),
            &env,
            Some("OTHER"),
            true,
            None,
            cancel.clone(),
        )
        .await
        .unwrap();
        assert_eq!(key.expose(), "explicit-secret");
        assert!(!format!("{key:?}").contains("explicit-secret"));
        assert_eq!(
            resolve_key(None, &env, Some("OTHER"), true, None, cancel.clone())
                .await
                .unwrap()
                .expose(),
            "alternate-secret"
        );
        assert_eq!(
            resolve_key(None, &env, None, true, None, cancel.clone())
                .await
                .unwrap()
                .expose(),
            "environment-secret"
        );
        assert!(
            resolve_key(None, &EnvMap::new(), None, true, None, cancel)
                .await
                .is_err()
        );
    }
}
