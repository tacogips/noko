//! Explicit environment based profile resolution.
use crate::{error::TikTokError, fs::read_private, json::verify_no_duplicate_keys};
use noko_tool_kit::EnvMap;
use serde::Deserialize;
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Configuration {
    pub schema_version: u32,
    pub profiles: Vec<Profile>,
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Profile {
    pub id: String,
    pub capability: String,
    pub api_version: String,
    pub access_token_environment_variable: String,
    pub advertiser_ids: Vec<String>,
    pub operations: Vec<String>,
    pub app_id: Option<String>,
    pub app_secret_environment_variable: Option<String>,
}
fn invalid() -> TikTokError {
    TikTokError::InvalidConfiguration("invalid profile configuration".into())
}
fn env_name(s: &str) -> bool {
    !matches!(s, "HOME" | "PATH" | "USER" | "LOGNAME" | "SHELL")
        && (1..=128).contains(&s.len())
        && s.bytes().next().is_some_and(|b| b.is_ascii_uppercase())
        && s.bytes()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
}
fn profile_id(s: &str) -> bool {
    (1..=64).contains(&s.len())
        && s.bytes().next().is_some_and(|b| b.is_ascii_lowercase())
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}
impl Profile {
    fn validate(&self) -> Result<(), TikTokError> {
        let reads = [
            "advertisers.list",
            "advertisers.get",
            "campaigns.list",
            "adgroups.list",
            "ads.list",
            "reports.integrated",
        ];
        let writes = [
            "campaigns.status.update",
            "adgroups.status.update",
            "ads.status.update",
        ];
        let allowed = match self.capability.as_str() {
            "reader" => &reads[..],
            "writer" => &writes[..],
            _ => return Err(invalid()),
        };
        if !profile_id(&self.id)
            || self.api_version != "v1.3"
            || !env_name(&self.access_token_environment_variable)
            || self.advertiser_ids.is_empty()
            || self.operations.is_empty()
        {
            return Err(invalid());
        }
        let mut ids = HashSet::new();
        for id in &self.advertiser_ids {
            if id.len() > 64
                || !id
                    .bytes()
                    .next()
                    .is_some_and(|b| (b'1'..=b'9').contains(&b))
                || !id.bytes().all(|b| b.is_ascii_digit())
                || !ids.insert(id)
            {
                return Err(invalid());
            }
        }
        let mut ops = HashSet::new();
        for op in &self.operations {
            if !allowed.contains(&op.as_str()) || !ops.insert(op) {
                return Err(invalid());
            }
        }
        let has_app = self.operations.iter().any(|op| op == "advertisers.list");
        if has_app {
            if self.app_id.as_deref().is_none_or(str::is_empty)
                || !self
                    .app_secret_environment_variable
                    .as_deref()
                    .is_some_and(env_name)
            {
                return Err(invalid());
            }
        } else if self.app_id.is_some() || self.app_secret_environment_variable.is_some() {
            return Err(invalid());
        }
        Ok(())
    }
}
impl Configuration {
    pub fn select(&self, id: &str, capability: &str) -> Result<&Profile, TikTokError> {
        let profile = self
            .profiles
            .iter()
            .find(|p| p.id == id)
            .ok_or_else(invalid)?;
        if profile.capability != capability {
            return Err(TikTokError::UnauthorizedOperation(
                "profile capability does not permit this operation".into(),
            ));
        }
        Ok(profile)
    }
}
pub fn config_path(explicit: Option<&Path>, env: &EnvMap) -> Result<PathBuf, TikTokError> {
    let canonical = env
        .get("NOKO_TIKTOK_BUSINESS_CONFIG")
        .filter(|s| !s.is_empty());
    let legacy = env
        .get("TIKTOK_BUSINESS_GATEWAY_CONFIG")
        .filter(|s| !s.is_empty());
    if canonical.zip(legacy).is_some_and(|(a, b)| a != b) {
        return Err(TikTokError::InvalidConfiguration(
            "conflicting configuration paths".into(),
        ));
    }
    if let Some(path) = explicit {
        return Ok(path.to_path_buf());
    }
    if let Some(path) = canonical.or(legacy) {
        return Ok(PathBuf::from(path));
    }
    let home = env
        .get("HOME")
        .filter(|s| !s.is_empty())
        .ok_or_else(invalid)?;
    Ok(Path::new(home).join(".config/tiktok-business-gateway/profiles.json"))
}
pub fn load(path: &Path) -> Result<Configuration, TikTokError> {
    let bytes = read_private(path)?;
    let text = std::str::from_utf8(&bytes).map_err(|_| invalid())?;
    verify_no_duplicate_keys(text).map_err(|_| invalid())?;
    let config: Configuration = serde_json::from_str(text).map_err(|_| invalid())?;
    if config.schema_version != 1 || config.profiles.is_empty() {
        return Err(invalid());
    }
    let mut ids = HashSet::new();
    for profile in &config.profiles {
        profile.validate()?;
        if !ids.insert(&profile.id) {
            return Err(invalid());
        }
    }
    Ok(config)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn config_precedence() {
        let mut env = EnvMap::new();
        env.insert("HOME".into(), "/home/test".into());
        env.insert(
            "TIKTOK_BUSINESS_GATEWAY_CONFIG".into(),
            "/tmp/config".into(),
        );
        assert_eq!(
            config_path(Some(Path::new("/explicit")), &env).unwrap(),
            PathBuf::from("/explicit")
        );
        assert_eq!(
            config_path(None, &env).unwrap(),
            PathBuf::from("/tmp/config")
        );
    }
    #[test]
    fn config_conflicts_and_fallbacks_fail_closed() {
        let mut env = EnvMap::new();
        env.insert("HOME".into(), "/home/test".into());
        assert_eq!(
            config_path(None, &env).unwrap(),
            PathBuf::from("/home/test/.config/tiktok-business-gateway/profiles.json")
        );
        env.insert(
            "NOKO_TIKTOK_BUSINESS_CONFIG".into(),
            "/tmp/canonical".into(),
        );
        assert_eq!(
            config_path(None, &env).unwrap(),
            PathBuf::from("/tmp/canonical")
        );
        env.insert(
            "TIKTOK_BUSINESS_GATEWAY_CONFIG".into(),
            "/tmp/canonical".into(),
        );
        assert_eq!(
            config_path(None, &env).unwrap(),
            PathBuf::from("/tmp/canonical")
        );
        env.insert(
            "TIKTOK_BUSINESS_GATEWAY_CONFIG".into(),
            "/tmp/different".into(),
        );
        assert!(matches!(
            config_path(None, &env),
            Err(TikTokError::InvalidConfiguration(_))
        ));
    }

    #[cfg(unix)]
    #[test]
    fn schema_validation_and_capability_are_fail_closed() {
        use serde_json::json;
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("profiles.json");
        let write = |data: &str| {
            std::fs::write(&path, data).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        };
        let valid = json!({"schemaVersion":1,"profiles":[{"id":"reader","capability":"reader","apiVersion":"v1.3","accessTokenEnvironmentVariable":"TEST_TOKEN","advertiserIds":["123"],"operations":["campaigns.list"]}]});
        write(&valid.to_string());
        let config = load(&path).unwrap();
        assert!(config.select("reader", "reader").is_ok());
        assert!(matches!(
            config.select("reader", "writer"),
            Err(TikTokError::UnauthorizedOperation(_))
        ));
        write(r#"{"schemaVersion":1,"schemaVersion":1,"profiles":[]}"#);
        assert!(load(&path).is_err());
        let mut invalid = valid.clone();
        invalid["schemaVersion"] = json!(2);
        write(&invalid.to_string());
        assert!(load(&path).is_err());
        invalid = valid.clone();
        invalid["profiles"][0]["capability"] = json!("admin");
        write(&invalid.to_string());
        assert!(load(&path).is_err());
        invalid = valid.clone();
        invalid["profiles"][0]["operations"] = json!(["ads.status.update"]);
        write(&invalid.to_string());
        assert!(load(&path).is_err());
        invalid = valid.clone();
        invalid["profiles"][0]["operations"] = json!(["advertisers.list"]);
        write(&invalid.to_string());
        assert!(load(&path).is_err());
        invalid["profiles"][0]["appId"] = json!("42");
        invalid["profiles"][0]["appSecretEnvironmentVariable"] = json!("TEST_SECRET");
        write(&invalid.to_string());
        assert!(load(&path).is_ok());
        invalid["profiles"][0]["appSecretEnvironmentVariable"] = json!("bad-secret");
        write(&invalid.to_string());
        assert!(load(&path).is_err());
    }
}
