//! Strict configuration parsing and injected environment aliases.
use std::collections::BTreeMap;

use noko_tool_kit::EnvMap;

/// Supported configuration values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConfigValue {
    Text(String),
    Integer(String),
    Boolean(bool),
}

/// A configuration keyed by section and key; the root section is empty.
pub type Config = BTreeMap<(String, String), ConfigValue>;

/// Invalid or unsupported configuration syntax.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("invalid configuration at line {line}")]
pub struct ConfigError {
    pub line: usize,
}

fn valid_key(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}

fn value(raw: &str) -> Option<ConfigValue> {
    let raw = raw.trim();
    match raw {
        "true" => return Some(ConfigValue::Boolean(true)),
        "false" => return Some(ConfigValue::Boolean(false)),
        _ => {}
    }
    if let Some(inner) = raw.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
        if inner.contains(['"', '\\', '\n', '\r']) {
            return None;
        }
        return Some(ConfigValue::Text(inner.to_owned()));
    }
    let digits = raw.strip_prefix('-').unwrap_or(raw);
    if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let normalized = digits.trim_start_matches('0');
    let normalized = if normalized.is_empty() {
        "0"
    } else {
        normalized
    };
    let sign = if raw.starts_with('-') && normalized != "0" {
        "-"
    } else {
        ""
    };
    Some(ConfigValue::Integer(format!("{sign}{normalized}")))
}

/// Parse the deliberately limited TOML subset, rejecting duplicate keys.
pub fn parse_config(input: &str) -> Result<Config, ConfigError> {
    let mut result = Config::new();
    let mut section = String::new();
    for (index, line) in input.lines().enumerate() {
        let error = ConfigError { line: index + 1 };
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            let name = line
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .ok_or(error)?
                .trim();
            if !valid_key(name) {
                return Err(error);
            }
            section = name.to_owned();
            continue;
        }
        let (key, raw) = line.split_once('=').ok_or(error)?;
        let key = key.trim();
        if !valid_key(key) || raw.contains('=') {
            return Err(error);
        }
        let parsed = value(raw).ok_or(error)?;
        if result
            .insert((section.clone(), key.to_owned()), parsed)
            .is_some()
        {
            return Err(error);
        }
    }
    Ok(result)
}

/// Resolve one Gmail environment suffix without reading the process environment.
pub fn gmail_env<'a>(
    env: &'a EnvMap,
    suffix: &str,
) -> Result<Option<&'a str>, noko_google_auth::env::EnvError> {
    let canonical = format!("NOKO_GMAIL_{suffix}");
    let legacy = format!("GMAIL_GATEWAY_{suffix}");
    noko_google_auth::env::resolve_alias(env, &canonical, &[&legacy])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn subset_accepts_values_and_rejects_unsupported_or_duplicate_syntax() {
        let parsed =
            parse_config("name = \"mail\"\n[retry]\ncount = -3\nenabled = true\n").unwrap();
        assert_eq!(
            parsed.get(&("retry".into(), "count".into())),
            Some(&ConfigValue::Integer("-3".into()))
        );
        assert_eq!(
            parsed.get(&("".into(), "name".into())),
            Some(&ConfigValue::Text("mail".into()))
        );
        let huge = "1234567890123456789012345678901234567890";
        let arbitrary = parse_config(&format!("huge = {huge}\nzero = -000")).unwrap();
        assert_eq!(
            arbitrary.get(&("".into(), "huge".into())),
            Some(&ConfigValue::Integer(huge.into()))
        );
        assert_eq!(
            arbitrary.get(&("".into(), "zero".into())),
            Some(&ConfigValue::Integer("0".into()))
        );
        for invalid in [
            "a=1\na=2",
            "a=[1]",
            "a=\"a\\nb\"",
            "[a.b]",
            "a=1 # comment",
            "a=+1",
            "a=\"x=y\"",
        ] {
            assert!(parse_config(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn environment_aliases_prefer_canonical_and_reject_conflicts() {
        let mut env = EnvMap::new();
        env.insert("GMAIL_GATEWAY_TEST".into(), "legacy".into());
        assert_eq!(gmail_env(&env, "TEST").unwrap(), Some("legacy"));
        env.insert("NOKO_GMAIL_TEST".into(), "legacy".into());
        assert_eq!(gmail_env(&env, "TEST").unwrap(), Some("legacy"));
        env.insert("NOKO_GMAIL_TEST".into(), "other".into());
        assert!(gmail_env(&env, "TEST").is_err());
    }
}
