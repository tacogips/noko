#![forbid(unsafe_code)]
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_tool_kit::EnvMap;
use serde::Deserialize;
use std::path::PathBuf;

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct AppleConfig {
    pub write_retry: WriteRetry,
    pub storage: Storage,
    pub limits: Limits,
    pub domains: Domains,
    pub mail: Mail,
    pub notifications: Notifications,
    pub phone_calls: PhoneCalls,
}
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct WriteRetry {
    pub max_retries: u32,
    pub initial_delay_secs: u64,
    pub deadline_secs: u64,
}
impl Default for WriteRetry {
    fn default() -> Self {
        Self {
            max_retries: 3,
            initial_delay_secs: 2,
            deadline_secs: 30,
        }
    }
}
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Storage {
    pub cache_dir: PathBuf,
    pub max_cache_bytes: u64,
    pub download_ttl_secs: u64,
    pub download_secret: String,
}
impl Default for Storage {
    fn default() -> Self {
        Self {
            cache_dir: PathBuf::new(),
            max_cache_bytes: 268_435_456,
            download_ttl_secs: 3600,
            download_secret: String::new(),
        }
    }
}
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Limits {
    pub max_items: u32,
    pub max_body_bytes: u64,
    pub max_attachment_bytes: u64,
}
impl Default for Limits {
    fn default() -> Self {
        Self {
            max_items: 100,
            max_body_bytes: 1_048_576,
            max_attachment_bytes: 25_165_824,
        }
    }
}
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Domains {
    pub permissions: bool,
    pub calendar: bool,
    pub notes: bool,
    pub mail: bool,
    pub notifications: bool,
    pub clock: bool,
    pub phone_calls: bool,
}
impl Default for Domains {
    fn default() -> Self {
        Self {
            permissions: true,
            calendar: true,
            notes: true,
            mail: true,
            notifications: true,
            clock: true,
            phone_calls: false,
        }
    }
}
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Mail {
    pub mail_root: Option<PathBuf>,
}
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Notifications {
    pub helper_app_path: Option<PathBuf>,
}
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct PhoneCalls {
    pub virtual_audio_device_uid: Option<String>,
    pub capture_audio_device_uid: Option<String>,
}
impl AppleConfig {
    /// Load a bounded host-owned configuration file without following symlinks.
    pub fn load(env: &EnvMap) -> Result<Self, AppleError> {
        let path = config_path(env)?;
        let cache_override = env_value(env, "NOKO_APPLE_CACHE_DIR", "APPLE_GATEWAY_CACHE_DIR")?;
        let policy = noko_fsafe::OwnerCheck {
            want_dir: false,
            allowed_perm: None,
            require_single_link: true,
        };
        let bytes = noko_fsafe::read_private(&path, 1_048_576, &policy).map_err(|_| {
            AppleError::coded(ErrorCode::InvalidConfig, "Unable to read configuration")
        })?;
        let source = std::str::from_utf8(&bytes).map_err(|_| {
            AppleError::coded(ErrorCode::InvalidConfig, "Invalid configuration encoding")
        })?;
        let mut config = Self::parse(source)?;
        if let Some(path) = cache_override {
            config.storage.cache_dir = path.into();
        } else if config.storage.cache_dir.as_os_str().is_empty() {
            config.storage.cache_dir = cache_path(env)?;
        }
        Ok(config)
    }
    pub fn parse(source: &str) -> Result<Self, AppleError> {
        toml::from_str(source)
            .map_err(|_| AppleError::coded(ErrorCode::InvalidConfig, "Invalid configuration"))
    }
}
/// Resolve an alias pair without disclosing its values or legacy names.
pub fn env_value<'a>(
    env: &'a EnvMap,
    name: &str,
    legacy: &str,
) -> Result<Option<&'a str>, AppleError> {
    let a = env.get(name);
    let b = env.get(legacy);
    if matches!((a, b), (Some(x), Some(y)) if x != y) {
        return Err(AppleError::coded(
            ErrorCode::InvalidConfig,
            "Conflicting configuration environment values",
        ));
    }
    Ok(a.or(b).map(String::as_str))
}
pub fn config_path(env: &EnvMap) -> Result<PathBuf, AppleError> {
    if let Some(path) = env_value(env, "NOKO_APPLE_CONFIG", "APPLE_GATEWAY_CONFIG")? {
        return Ok(path.into());
    }
    let home = env.get("HOME").ok_or_else(|| {
        AppleError::coded(ErrorCode::InvalidConfig, "Home directory is unavailable")
    })?;
    Ok(PathBuf::from(home).join(".config/apple-gateway/config.toml"))
}
pub fn cache_path(env: &EnvMap) -> Result<PathBuf, AppleError> {
    if let Some(path) = env_value(env, "NOKO_APPLE_CACHE_DIR", "APPLE_GATEWAY_CACHE_DIR")? {
        return Ok(path.into());
    }
    let home = env.get("HOME").ok_or_else(|| {
        AppleError::coded(ErrorCode::InvalidConfig, "Home directory is unavailable")
    })?;
    Ok(PathBuf::from(home).join(".cache/apple-gateway"))
}
pub fn host_owned_equal(
    info: &noko_fsafe::FileInfo,
    euid: u32,
) -> Result<(), noko_fsafe::FsafeError> {
    noko_fsafe::check_owner_policy(
        info,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            allowed_perm: None,
            require_single_link: true,
        },
        euid,
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn load_resolves_cache_and_rejects_alias_conflicts() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.toml");
        std::fs::write(&path, "[storage]\ncache_dir = '/configured'\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let mut env = EnvMap::from([
            (
                "NOKO_APPLE_CONFIG".into(),
                path.to_string_lossy().into_owned(),
            ),
            ("HOME".into(), "/home/test".into()),
        ]);
        assert_eq!(
            AppleConfig::load(&env).unwrap().storage.cache_dir,
            PathBuf::from("/configured")
        );
        env.insert("NOKO_APPLE_CACHE_DIR".into(), "/override".into());
        assert_eq!(
            AppleConfig::load(&env).unwrap().storage.cache_dir,
            PathBuf::from("/override")
        );
        env.insert("APPLE_GATEWAY_CACHE_DIR".into(), "/different".into());
        assert!(AppleConfig::load(&env).is_err());
        env.remove("NOKO_APPLE_CACHE_DIR");
        env.remove("APPLE_GATEWAY_CACHE_DIR");
        std::fs::write(&path, "").unwrap();
        assert_eq!(
            AppleConfig::load(&env).unwrap().storage.cache_dir,
            PathBuf::from("/home/test/.cache/apple-gateway")
        );
    }

    #[test]
    fn rejects_unknown_and_conflicting_values() {
        assert!(AppleConfig::parse("[storage]\nunknown = 1").is_err());
        assert!(AppleConfig::parse("[unknown]\na = 1").is_err());
        let env = EnvMap::from([
            ("NOKO_APPLE_CONFIG".into(), "a".into()),
            ("APPLE_GATEWAY_CONFIG".into(), "b".into()),
        ]);
        assert!(config_path(&env).is_err());
    }
}
