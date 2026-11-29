//! Strict Instagram configuration and profile selection.
use crate::SecretRef;
use noko_tool_kit::EnvMap;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
};

/// A validated credential profile retaining supported keys.
#[derive(Debug, Clone, PartialEq)]
pub struct Credential {
    pub id: String,
    pub access_mode: String,
    pub fields: BTreeMap<String, toml::Value>,
}
/// Parsed configuration.
#[derive(Debug, Clone, PartialEq)]
pub struct Config {
    pub default_credential: Option<String>,
    pub credentials: Vec<Credential>,
}

/// Parse the supported single-line TOML subset, failing closed on other syntax.
pub fn parse(input: &str) -> Result<Config, &'static str> {
    let mut default_credential = None;
    let mut tables: Vec<BTreeMap<String, toml::Value>> = Vec::new();
    let mut seen_ids = BTreeSet::new();
    for raw in input.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line == "[[credentials]]" {
            tables.push(BTreeMap::new());
            continue;
        }
        if line.starts_with('[') {
            return Err("CONFIG_INVALID");
        }
        let (key, value) = line.split_once('=').ok_or("CONFIG_INVALID")?;
        let key = key.trim();
        let value = value.trim();
        if !(value.starts_with('"') || value.starts_with('\'') || value.starts_with('[')) {
            return Err("CONFIG_INVALID");
        }
        let parsed: toml::Table = format!("value = {value}")
            .parse()
            .map_err(|_| "CONFIG_INVALID")?;
        let parsed = parsed.get("value").cloned().ok_or("CONFIG_INVALID")?;
        if !parsed.is_str()
            && !parsed
                .as_array()
                .is_some_and(|arr| arr.iter().all(toml::Value::is_str))
        {
            return Err("CONFIG_INVALID");
        }
        if let Some(table) = tables.last_mut() {
            if !matches!(
                key,
                "id" | "provider"
                    | "access_mode"
                    | "app_id_ref"
                    | "app_secret_ref"
                    | "access_token_ref"
                    | "oembed_access_token_ref"
                    | "instagram_user_id"
                    | "page_id"
                    | "scopes"
                    | "login_type"
                    | "login_mode"
                    | "webhook_verify_token_ref"
                    | "features"
            ) {
                return Err("CONFIG_INVALID");
            }
            let key = if key == "login_mode" {
                "login_type"
            } else {
                key
            };
            if table.insert(key.to_owned(), parsed).is_some() {
                return Err("CONFIG_INVALID");
            }
        } else if key == "default_credential" && default_credential.is_none() {
            default_credential = Some(parsed.as_str().ok_or("CONFIG_INVALID")?.to_owned());
        } else {
            return Err("CONFIG_INVALID");
        }
    }
    let mut credentials = Vec::new();
    for fields in tables {
        let id = fields
            .get("id")
            .and_then(toml::Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or("CONFIG_INVALID")?
            .to_owned();
        if !seen_ids.insert(id.clone())
            || fields.get("provider").and_then(toml::Value::as_str) != Some("meta-instagram")
        {
            return Err("CONFIG_INVALID");
        }
        let access_mode = fields
            .get("access_mode")
            .and_then(toml::Value::as_str)
            .filter(|s| matches!(*s, "read" | "write"))
            .ok_or("CONFIG_INVALID")?
            .to_owned();
        for (key, value) in &fields {
            if key.ends_with("_ref") {
                SecretRef::parse(value.as_str().ok_or("CONFIG_INVALID")?)?;
            } else if matches!(key.as_str(), "scopes" | "features") {
                if !value.is_array() {
                    return Err("CONFIG_INVALID");
                }
            } else if !value.is_str() {
                return Err("CONFIG_INVALID");
            }
        }
        credentials.push(Credential {
            id,
            access_mode,
            fields,
        });
    }
    Ok(Config {
        default_credential,
        credentials,
    })
}
impl Config {
    /// Select an explicit, default, or first profile and enforce its tier.
    pub fn profile(&self, id: Option<&str>, mode: &str) -> Result<&Credential, &'static str> {
        let id = id.or(self.default_credential.as_deref());
        let profile = match id {
            Some(id) => self.credentials.iter().find(|c| c.id == id),
            None => self.credentials.first(),
        }
        .ok_or("CONFIG_INVALID")?;
        if profile.access_mode != mode {
            return Err("CAPABILITY_DENIED");
        }
        Ok(profile)
    }
}
/// Resolve the configuration path without reading process environment.
pub fn discover(explicit: Option<&str>, env: &EnvMap) -> Result<PathBuf, &'static str> {
    if let Some(path) = explicit {
        return Ok(path.into());
    }
    let canonical = env.get("NOKO_INSTAGRAM_CONFIG");
    let legacy = env.get("INSTAGRAM_GATEWAY_CONFIG");
    if canonical.zip(legacy).is_some_and(|(a, b)| a != b) {
        return Err("CONFIG_INVALID");
    }
    if let Some(path) = canonical.or(legacy) {
        return Ok(path.into());
    }
    if let Some(path) = env.get("XDG_CONFIG_HOME").filter(|s| !s.is_empty()) {
        return Ok(PathBuf::from(path).join("instagram-gateway/config.toml"));
    }
    env.get("HOME")
        .filter(|s| !s.is_empty())
        .map(|p| PathBuf::from(p).join(".config/instagram-gateway/config.toml"))
        .ok_or("CONFIG_INVALID")
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn strict_config() {
        let valid = "default_credential = \"one\"\n[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"read\"\naccess_token_ref = \"env:TOKEN\"\nlogin_mode = \"instagram\"\nscopes = [\"a\", \"b\"]\n";
        let config = parse(valid).expect("valid");
        assert!(config.profile(None, "read").is_ok());
        assert!(config.profile(None, "write").is_err());
        for bad in [
            valid.replace("env:TOKEN", "literal:tok"),
            format!("{valid}bad = \"x\"\n"),
            format!("{valid}[other]\n"),
            format!(
                "{valid}[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"read\"\n"
            ),
        ] {
            assert!(parse(&bad).is_err());
        }
    }
}
