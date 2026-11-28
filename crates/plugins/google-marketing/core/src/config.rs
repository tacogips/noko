//! Strict, side-effect-free profile validation.
use serde::Deserialize;
use std::{
    collections::HashSet,
    path::{Component, Path, PathBuf},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    profiles: Vec<Profile>,
}

/// A configured product and its credential location.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Profile {
    pub id: String,
    pub product: ProfileProduct,
    pub token_path: PathBuf,
    pub developer_token: Option<String>,
}

/// Marketing product selected by a profile.
#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum ProfileProduct {
    GoogleAds,
    #[serde(rename = "adsense")]
    AdSense,
    #[serde(rename = "admob")]
    AdMob,
    AnalyticsData,
    SearchConsole,
}

/// Profile loading and validation errors without credential contents.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("invalid profile configuration")]
    Parse,
    #[error("duplicate or empty profile ID")]
    DuplicateId,
    #[error("token path collides with configuration path")]
    PathCollision,
    #[error("Google Ads requires a developer token")]
    MissingDeveloperToken,
    #[error("invalid configuration or token path")]
    InvalidPath,
}

fn normalize(path: &Path) -> Result<PathBuf, ConfigError> {
    let mut result = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if !result.pop() {
                    return Err(ConfigError::InvalidPath);
                }
            }
            _ => result.push(part.as_os_str()),
        }
    }
    Ok(result)
}

impl ProfileProduct {
    /// Canonical command-line product name.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::GoogleAds => "google-ads",
            Self::AdSense => "adsense",
            Self::AdMob => "admob",
            Self::AnalyticsData => "analytics-data",
            Self::SearchConsole => "search-console",
        }
    }
}

/// Parse profiles and reject invalid configurations before credential I/O.
pub fn parse_profiles(input: &str, config_path: &Path) -> Result<Vec<Profile>, ConfigError> {
    let doc: Document = toml::from_str(input).map_err(|_| ConfigError::Parse)?;
    let config_path = normalize(config_path)?;
    let parent = config_path.parent().ok_or(ConfigError::InvalidPath)?;
    let mut ids = HashSet::new();
    for profile in &doc.profiles {
        let id = profile.id.trim().to_lowercase();
        if id.is_empty() || !ids.insert(id) {
            return Err(ConfigError::DuplicateId);
        }
        if profile.token_path.as_os_str().is_empty() {
            return Err(ConfigError::InvalidPath);
        }
        let token_path = if profile.token_path.is_absolute() {
            profile.token_path.clone()
        } else {
            parent.join(&profile.token_path)
        };
        if normalize(&token_path)? == config_path {
            return Err(ConfigError::PathCollision);
        }
        if profile.product == ProfileProduct::GoogleAds
            && profile
                .developer_token
                .as_deref()
                .is_none_or(|v| v.trim().is_empty())
        {
            return Err(ConfigError::MissingDeveloperToken);
        }
    }
    Ok(doc.profiles)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_duplicate_and_collision_and_missing_token() {
        let duplicate = "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='a'\n[[profiles]]\nid='A'\nproduct='adsense'\ntoken_path='b'\n";
        assert!(matches!(
            parse_profiles(duplicate, Path::new("/tmp/config.toml")),
            Err(ConfigError::DuplicateId)
        ));
        let collision = "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='./config.toml'\n";
        assert!(matches!(
            parse_profiles(collision, Path::new("/tmp/config.toml")),
            Err(ConfigError::PathCollision)
        ));
        let missing = "[[profiles]]\nid='a'\nproduct='google-ads'\ntoken_path='token'\n";
        assert!(matches!(
            parse_profiles(missing, Path::new("/tmp/config.toml")),
            Err(ConfigError::MissingDeveloperToken)
        ));
    }
    #[test]
    fn rejects_unknown_keys() {
        let input = "[[profiles]]\nid='a'\nproduct='adsense'\ntoken_path='a'\nunknown=true\n";
        assert!(matches!(
            parse_profiles(input, Path::new("/tmp/config.toml")),
            Err(ConfigError::Parse)
        ));
    }
}
