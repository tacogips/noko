use noko_plugin_wrike_core::{
    Secret,
    auth::{
        AuthConfig, FileTokenStore,
        oauth::{self, OAuthError, Opener},
    },
};
use noko_tool_kit::EnvMap;

fn store(env: &EnvMap, config: &AuthConfig) -> Result<FileTokenStore, String> {
    let home = env.get("HOME").ok_or("Home directory is required")?;
    let id = config
        .client_id
        .as_deref()
        .filter(|s| !s.is_empty())
        .ok_or("OAuth client ID is required")?;
    FileTokenStore::new(
        std::path::Path::new(home).join(".noko/wrike"),
        &config.api_base_url,
        id,
    )
    .map_err(|_| "Invalid authentication configuration".into())
}
/// Load the stored access token when no explicit token is provided.
pub fn stored_token(env: &EnvMap) -> Result<Option<Secret>, String> {
    let config = AuthConfig::from_env(env).map_err(|_| "Invalid authentication configuration")?;
    if config.client_id.is_none() {
        return Ok(None);
    }
    let store = store(env, &config)?;
    if !store
        .status()
        .map_err(|_| "Unable to inspect authentication")?
    {
        return Ok(None);
    }
    let record = store.load().map_err(|_| "Unable to load authentication")?;
    let json: serde_json::Value =
        serde_json::from_str(record.expose()).map_err(|_| "Invalid stored authentication")?;
    let token = json
        .get("access_token")
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or("Invalid stored authentication")?;
    Ok(Some(Secret::new(token.to_owned())))
}
pub struct SystemOpener;
impl Opener for SystemOpener {
    fn open(&self, url: &url::Url) -> Result<(), OAuthError> {
        #[cfg(target_os = "macos")]
        let program = "open";
        #[cfg(not(target_os = "macos"))]
        let program = "xdg-open";
        let status = std::process::Command::new(program)
            .arg(url.as_str())
            .status()
            .map_err(|_| OAuthError::Browser)?;
        if status.success() {
            Ok(())
        } else {
            Err(OAuthError::Browser)
        }
    }
}
fn status_or_logout(action: &str, env: &EnvMap, config: &AuthConfig) -> Result<bool, String> {
    let external = config
        .access_token
        .as_ref()
        .is_some_and(|token| !token.expose().is_empty());
    if action == "status" && external {
        return Ok(true);
    }
    let stored = if config.client_id.as_deref().is_some_and(|id| !id.is_empty()) {
        let store = store(env, config)?;
        let present = store
            .status()
            .map_err(|_| "Unable to inspect authentication")?;
        if action == "logout" && present {
            store
                .logout()
                .map_err(|_| "Unable to remove authentication")?;
        }
        present && action == "status"
    } else {
        false
    };
    Ok(external || stored)
}
pub fn run(action: &str, env: &EnvMap, opener: &dyn Opener) -> Result<i32, String> {
    let config = AuthConfig::from_env(env).map_err(|_| "Invalid authentication configuration")?;
    match action {
        "status" | "logout" => {
            let present = status_or_logout(action, env, &config)?;
            println!("{{\"authenticated\":{present}}}");
        }
        "oauth2" => {
            let store = store(env, &config)?;
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| "Unable to start runtime")?;
            rt.block_on(oauth::authorize(&config, &store, opener))
                .map_err(|_| "OAuth authorization failed")?;
            println!("{{\"authenticated\":true}}");
        }
        _ => return Err("Unsupported authentication command".into()),
    }
    Ok(0)
}
#[cfg(test)]
mod tests {
    use super::*;
    struct FakeOpener(std::cell::Cell<bool>);
    impl Opener for FakeOpener {
        fn open(&self, url: &url::Url) -> Result<(), OAuthError> {
            self.0.set(true);
            assert_eq!(url.scheme(), "https");
            Err(OAuthError::Browser)
        }
    }

    #[test]
    fn oauth_uses_injected_opener_without_external_requests() {
        let home = tempfile::tempdir().unwrap();
        let env = EnvMap::from([
            ("HOME".into(), home.path().to_str().unwrap().into()),
            (
                "WRIKE_GATEWAY_API_CLIENT_ID".into(),
                "synthetic-client".into(),
            ),
        ]);
        let opener = FakeOpener(std::cell::Cell::new(false));
        assert!(run("oauth2", &env, &opener).is_err());
        assert!(opener.0.get());
    }

    #[test]
    fn explicit_token_remains_authenticated_after_logout() {
        let env = EnvMap::from([("WRIKE_GATEWAY_ACCESS_TOKEN".into(), "synthetic".into())]);
        let config = AuthConfig::from_env(&env).unwrap();
        assert!(status_or_logout("status", &env, &config).unwrap());
        assert!(status_or_logout("logout", &env, &config).unwrap());
        let env = EnvMap::new();
        let config = AuthConfig::from_env(&env).unwrap();
        assert!(!status_or_logout("status", &env, &config).unwrap());
    }
}
