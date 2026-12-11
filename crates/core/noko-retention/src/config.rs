//! Retention configuration discovery and policy resolution.
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

/// Explicitly supplied process environment.
pub type EnvMap = BTreeMap<String, String>;

/// Invalid or unreadable policy configuration.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("removed retention setting: {0}")]
    RemovedKey(String),
    #[error("conflicting environment settings: {0}")]
    Conflict(String),
    #[error("invalid retention configuration: {0}")]
    Invalid(String),
    #[error("configuration read failed: {0}")]
    Io(#[from] std::io::Error),
    #[error("configuration JSON failed: {0}")]
    Json(#[from] serde_json::Error),
}

/// Policy for a retention category.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct CategoryPolicy {
    #[serde(alias = "keep_forever")]
    pub keep_forever: bool,
    #[serde(alias = "max_age_days")]
    pub max_age_days: Option<u32>,
    #[serde(alias = "max_total_bytes")]
    pub max_total_bytes: Option<u64>,
    #[serde(alias = "keep_workflow_ids")]
    pub keep_workflow_ids: BTreeSet<String>,
}

/// Definition generation policy.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct DefinitionRetention {
    #[serde(alias = "keep_versions")]
    pub keep_versions: Option<u32>,
}

/// Optional settings from a single configuration source.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct RetentionConfig {
    pub automatic: Option<bool>,
    #[serde(alias = "min_interval_minutes")]
    pub min_interval_minutes: Option<u32>,
    pub results: Option<CategoryPolicy>,
    pub logs: Option<CategoryPolicy>,
    pub messages: Option<CategoryPolicy>,
    pub definitions: Option<DefinitionRetention>,
}

/// Complete effective policy for the selected project.
#[derive(Debug, Clone)]
pub struct EffectiveRetentionPolicy {
    pub automatic: bool,
    pub min_interval_minutes: u32,
    pub results: CategoryPolicy,
    pub logs: CategoryPolicy,
    pub messages: Option<CategoryPolicy>,
    pub definitions: DefinitionRetention,
}

fn alias<'a>(env: &'a EnvMap, primary: &str, legacy: &str) -> Result<Option<&'a str>, ConfigError> {
    let a = env
        .get(primary)
        .map(String::as_str)
        .filter(|s| !s.is_empty());
    let b = env
        .get(legacy)
        .map(String::as_str)
        .filter(|s| !s.is_empty());
    if a.is_some() && b.is_some() && a != b {
        return Err(ConfigError::Conflict(primary.into()));
    }
    Ok(a.or(b))
}

fn discover(base: &Path) -> Result<RetentionConfig, ConfigError> {
    for name in [".noko", ".riela"] {
        let path = base.join(name).join("config.json");
        match std::fs::read(path) {
            Ok(bytes) => {
                let value: serde_json::Value = serde_json::from_slice(&bytes)?;
                if value.get("gc").is_some() {
                    return Err(ConfigError::RemovedKey("gc".into()));
                }
                return value
                    .get("retention")
                    .cloned()
                    .map_or(Ok(RetentionConfig::default()), |v| {
                        serde_json::from_value(v).map_err(Into::into)
                    });
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
    }
    Ok(RetentionConfig::default())
}

fn merge(base: &mut RetentionConfig, next: RetentionConfig) {
    if next.automatic.is_some() {
        base.automatic = next.automatic;
    }
    if next.min_interval_minutes.is_some() {
        base.min_interval_minutes = next.min_interval_minutes;
    }
    if next.results.is_some() {
        base.results = next.results;
    }
    if next.logs.is_some() {
        base.logs = next.logs;
    }
    if next.messages.is_some() {
        base.messages = next.messages;
    }
    if next.definitions.is_some() {
        base.definitions = next.definitions;
    }
}

fn validate_category(value: &CategoryPolicy, results: bool) -> Result<(), ConfigError> {
    if value
        .max_age_days
        .is_some_and(|x| !(1..=36_500).contains(&x))
        || value
            .max_total_bytes
            .is_some_and(|x| !(1..=(1_u64 << 50)).contains(&x))
        || (!results && !value.keep_workflow_ids.is_empty())
    {
        return Err(ConfigError::Invalid(
            "category bounds or keepWorkflowIds".into(),
        ));
    }
    Ok(())
}

/// Which categories carry limits or `keepForever` from a configuration source,
/// as opposed to the built-in defaults.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ConfiguredCategories {
    pub results: bool,
    pub logs: bool,
    pub messages: bool,
}

/// Resolve home, project and environment settings without reading process environment.
pub fn load_effective_policy(
    home: &Path,
    project: &Path,
    env: &EnvMap,
) -> Result<EffectiveRetentionPolicy, ConfigError> {
    load_policy_with_sources(home, project, env).map(|(policy, _)| policy)
}

/// Resolve the effective policy and report which categories were configured.
pub fn load_policy_with_sources(
    home: &Path,
    project: &Path,
    env: &EnvMap,
) -> Result<(EffectiveRetentionPolicy, ConfiguredCategories), ConfigError> {
    for key in ["NOKO_GC_RETENTION_DAYS", "RIELA_GC_RETENTION_DAYS"] {
        if env.get(key).is_some_and(|s| !s.is_empty()) {
            return Err(ConfigError::RemovedKey(key.into()));
        }
    }
    let mut config = discover(home)?;
    merge(&mut config, discover(project)?);
    if let Some(value) = alias(env, "NOKO_RETENTION", "RIELA_RETENTION")? {
        config = serde_json::from_str(value)?;
    }
    if let Some(value) = alias(env, "NOKO_RETENTION_AUTOMATIC", "RIELA_RETENTION_AUTOMATIC")? {
        config.automatic = Some(match value {
            "true" | "1" => true,
            "false" | "0" => false,
            _ => return Err(ConfigError::Invalid("automatic".into())),
        });
    }
    let specified = |category: &Option<CategoryPolicy>| {
        category.as_ref().is_some_and(|value| {
            value.keep_forever || value.max_age_days.is_some() || value.max_total_bytes.is_some()
        })
    };
    let configured = ConfiguredCategories {
        results: specified(&config.results),
        logs: specified(&config.logs),
        messages: specified(&config.messages),
    };
    let default_category = || CategoryPolicy {
        max_age_days: Some(30),
        ..CategoryPolicy::default()
    };
    let effective = EffectiveRetentionPolicy {
        automatic: config.automatic.unwrap_or(true),
        min_interval_minutes: config.min_interval_minutes.unwrap_or(60),
        results: config.results.unwrap_or_else(default_category),
        logs: config.logs.unwrap_or_else(default_category),
        messages: config.messages,
        definitions: config.definitions.unwrap_or_default(),
    };
    if !(1..=10_080).contains(&effective.min_interval_minutes)
        || effective
            .definitions
            .keep_versions
            .is_some_and(|x| x > 10_000)
    {
        return Err(ConfigError::Invalid("policy bounds".into()));
    }
    validate_category(&effective.results, true)?;
    validate_category(&effective.logs, false)?;
    if let Some(messages) = &effective.messages {
        validate_category(messages, false)?;
    }
    Ok((effective, configured))
}
