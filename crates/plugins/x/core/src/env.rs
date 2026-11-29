//! Configuration resolution over an explicitly supplied environment snapshot.

use std::collections::BTreeMap;
use zeroize::Zeroizing;

use crate::error::{XError, XErrorCode};

/// Environment snapshot supplied by the executable, never read from the process here.
pub type EnvMap = BTreeMap<String, String>;

/// Resolve a canonical key and its legacy aliases, rejecting conflicting values.
pub fn resolve<'a>(
    env: &'a EnvMap,
    canonical: &str,
    aliases: &[&str],
) -> Result<Option<&'a str>, XError> {
    let mut selected = None;
    for key in std::iter::once(canonical).chain(aliases.iter().copied()) {
        if let Some(value) = env.get(key).filter(|value| !value.is_empty()) {
            if selected.is_some_and(|previous| previous != value) {
                return Err(XError::new(
                    XErrorCode::ValidationError,
                    "Conflicting configuration values",
                ));
            }
            selected = Some(value.as_str());
        }
    }
    Ok(selected)
}

/// Resolve the digest account without an implicit account default.
pub fn digest_account(env: &EnvMap) -> Result<Option<&str>, XError> {
    resolve(
        env,
        "NOKO_X_DIGEST_ACCOUNT_USERNAME",
        &["RIELA_X_DIGEST_ACCOUNT_USERNAME", "X_GW_ACCOUNT_USERNAME"],
    )
}

/// Secret value erased when dropped and omitted from debug output.
#[derive(Default)]
pub struct Secret(Zeroizing<String>);

impl Secret {
    #[must_use]
    pub fn new(value: String) -> Self {
        Self(Zeroizing::new(value))
    }
    #[must_use]
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Secret([REDACTED])")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_conflicting_account_aliases() {
        let mut env = EnvMap::new();
        assert!(digest_account(&env).is_ok_and(|v| v.is_none()));
        env.insert("NOKO_X_DIGEST_ACCOUNT_USERNAME".into(), "one".into());
        env.insert("X_GW_ACCOUNT_USERNAME".into(), "two".into());
        assert!(digest_account(&env).is_err());
        env.insert("X_GW_ACCOUNT_USERNAME".into(), "one".into());
        assert_eq!(digest_account(&env).ok().flatten(), Some("one"));
    }

    #[test]
    fn secret_debug_does_not_disclose_value() {
        assert!(!format!("{:?}", Secret::new("sensitive".into())).contains("sensitive"));
    }
}
