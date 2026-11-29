//! Explicit environment snapshot and compatibility binding.
use crate::InvalidInput;
use noko_tool_kit::EnvMap;

/// Supported configuration keys; legacy names stay confined to this module.
#[derive(Clone, Copy, Debug)]
pub enum Key {
    AccessToken,
    AppAccessToken,
    AppId,
    AppSecret,
    RedirectUri,
    AuthCode,
    InputToken,
    WebhookVerifyToken,
}
impl Key {
    fn suffix(self) -> &'static str {
        match self {
            Self::AccessToken => "ACCESS_TOKEN",
            Self::AppAccessToken => "APP_ACCESS_TOKEN",
            Self::AppId => "APP_ID",
            Self::AppSecret => "APP_SECRET",
            Self::RedirectUri => "REDIRECT_URI",
            Self::AuthCode => "AUTH_CODE",
            Self::InputToken => "INPUT_TOKEN",
            Self::WebhookVerifyToken => "WEBHOOK_VERIFY_TOKEN",
        }
    }
}
/// Resolve canonical and compatibility names, rejecting conflicting values.
pub fn resolve(env: &EnvMap, key: Key) -> Result<Option<&str>, InvalidInput> {
    let suffix = key.suffix();
    let canonical = env
        .get(&format!("NOKO_THREADS_{suffix}"))
        .map(String::as_str);
    let legacy = env.get(&format!("THREADS_{suffix}")).map(String::as_str);
    match (canonical, legacy) {
        (Some(a), Some(b)) if !a.is_empty() && !b.is_empty() && a != b => Err(InvalidInput),
        (Some(""), Some(b)) if !b.is_empty() => Ok(Some(b)),
        (Some(a), _) => Ok(Some(a)),
        (None, b) => Ok(b),
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_conflicts_without_exposing_values() {
        let mut env = EnvMap::new();
        env.insert("NOKO_THREADS_ACCESS_TOKEN".into(), "one".into());
        env.insert("THREADS_ACCESS_TOKEN".into(), "two".into());
        assert!(resolve(&env, Key::AccessToken).is_err());
        env.insert("NOKO_THREADS_ACCESS_TOKEN".into(), "".into());
        assert_eq!(resolve(&env, Key::AccessToken).unwrap(), Some("two"));
    }
}
