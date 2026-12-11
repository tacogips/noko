use std::{
    collections::{HashMap, HashSet},
    fmt,
    path::Path,
};

use serde::{Deserialize, Serialize, de};

use super::{EventMode, ManifestError, ManifestFields, STREAM_EVENT};

/// Validated storage identifier for an external plugin.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(transparent)]
pub struct PluginId(String);

impl PluginId {
    /// Validate a storage-safe identifier and reject reserved names.
    pub fn parse(value: &str) -> Result<Self, ManifestError> {
        if !valid_slug(value) || reserved_name(value) {
            return Err(ManifestError::InvalidPluginId);
        }
        Ok(Self(value.to_owned()))
    }

    /// Borrow the validated identifier.
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for PluginId {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for PluginId {
    fn deserialize<D: de::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::parse(&String::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

/// One executable declaration. The caller must resolve and pin it to an approved root.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct Executable(String);

impl Executable {
    /// Validate one portable relative path or bare executable name.
    pub fn parse(value: &str) -> Result<Self, ManifestError> {
        if value.split('/').any(|part| part.is_empty() || part == ".")
            || value.contains("..")
            || !value
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b"-_./".contains(&byte))
        {
            return Err(ManifestError::InvalidExecutable);
        }
        Ok(Self(value.to_owned()))
    }

    /// Borrow the original, validated manifest value.
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Borrow the declaration as a relative path.
    pub fn as_path(&self) -> &Path {
        Path::new(self.as_str())
    }

    /// Return a shipped binary name for lookup in the host's approved binary catalog.
    pub fn shipped_binary_name(&self) -> Option<&str> {
        let name = self.as_str();
        let suffix = name.strip_prefix("noko-")?;
        suffix
            .split('-')
            .all(|part| !part.is_empty() && part.bytes().all(lowercase_or_digit))
            .then_some(name)
    }
}

impl<'de> Deserialize<'de> for Executable {
    fn deserialize<D: de::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::parse(&String::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

pub(super) fn validate(manifest: &ManifestFields) -> Result<(), ManifestError> {
    if manifest.name.trim().is_empty()
        || manifest.name.len() > 128
        || manifest.name.chars().any(char::is_control)
    {
        return Err(invalid("name"));
    }
    if let Some(platforms) = &manifest.platforms {
        if platforms.is_empty() {
            return Err(invalid("platforms"));
        }
        if platforms.iter().collect::<HashSet<_>>().len() != platforms.len() {
            return Err(duplicate("platforms"));
        }
    }

    for hook in &manifest.build {
        valid_args(&hook.args, "build.args")?;
        valid_timeout(hook.timeout_seconds, 1800, "build.timeout_seconds")?;
    }
    unique_names(
        manifest.actions.iter().map(|hook| hook.name.as_str()),
        "actions.name",
    )?;
    unique_names(
        manifest.commands.iter().map(|hook| hook.name.as_str()),
        "commands.name",
    )?;
    unique_names(
        manifest.events.iter().map(|hook| hook.name.as_str()),
        "events.name",
    )?;
    unique_names(
        manifest.startup.iter().map(|hook| hook.name.as_str()),
        "startup.name",
    )?;

    let mut literal_workflows = HashSet::new();
    let mut canonical_workflows = HashMap::new();
    for action in &manifest.actions {
        valid_runtime_executable(&action.executable)?;
        valid_args(&action.args, "actions.args")?;
        valid_scopes(&action.host_scopes, "actions.host_scopes")?;
        valid_timeout(action.timeout_seconds, 3600, "actions.timeout_seconds")?;
        for id in &action.workflow_ids {
            let slug = workflow_slug(id)?;
            if !literal_workflows.insert(id) {
                return Err(duplicate("actions.workflow_ids"));
            }
            let previous = canonical_workflows.insert(slug, &action.name);
            if previous.is_some_and(|name| name != &action.name) {
                return Err(duplicate("actions.workflow_ids"));
            }
        }
    }
    for command in &manifest.commands {
        if reserved_name(&command.name) {
            return Err(invalid("commands.name"));
        }
        if command
            .description
            .as_ref()
            .is_some_and(|text| text.len() > 512 || text.chars().any(char::is_control))
        {
            return Err(invalid("commands.description"));
        }
        unique_names(
            command
                .flags
                .iter()
                .flatten()
                .map(|flag| flag.name.as_str()),
            "commands.flags.name",
        )?;
        valid_runtime_executable(&command.executable)?;
        valid_args(&command.args, "commands.args")?;
        valid_scopes(&command.host_scopes, "commands.host_scopes")?;
        valid_timeout(command.timeout_seconds, 3600, "commands.timeout_seconds")?;
    }
    for event in &manifest.events {
        valid_runtime_executable(&event.executable)?;
        valid_args(&event.args, "events.args")?;
        valid_scopes(&event.host_scopes, "events.host_scopes")?;
        if event.on.is_empty() || event.on.iter().any(|value| !identifier_token(value)) {
            return Err(invalid("events.on"));
        }
        match event.mode {
            EventMode::Stream if event.on.as_slice() != [STREAM_EVENT] => {
                return Err(invalid("events.on"));
            }
            EventMode::Oneshot if event.on.iter().any(|name| name == STREAM_EVENT) => {
                return Err(invalid("events.on"));
            }
            _ => {}
        }
        valid_timeout(
            event.timeout_seconds,
            if event.mode == EventMode::Stream {
                86400
            } else {
                3600
            },
            "events.timeout_seconds",
        )?;
        if event.env.len() > 32 {
            return Err(invalid("events.env"));
        }
        let mut seen = HashSet::new();
        for name in &event.env {
            if !granted_env_name_allowed(name) {
                return Err(invalid("events.env"));
            }
            if !seen.insert(name) {
                return Err(duplicate("events.env"));
            }
        }
    }
    for startup in &manifest.startup {
        valid_runtime_executable(&startup.executable)?;
        valid_args(&startup.args, "startup.args")?;
        valid_scopes(&startup.host_scopes, "startup.host_scopes")?;
    }
    Ok(())
}

use noko_sandbox::granted_environment_name_allowed as granted_env_name_allowed;

fn workflow_slug(id: &str) -> Result<&str, ManifestError> {
    if [
        "kaiba/",
        "noko/apple-",
        "riela/apple-",
        "riela/calendar-",
        "riela/event-",
        "vemna/apple-",
        "vemna/calendar-",
        "vemna/event-",
    ]
    .iter()
    .any(|prefix| id.starts_with(prefix))
    {
        return Err(ManifestError::ExcludedWorkflowId);
    }
    let (namespace, slug) = id
        .split_once('/')
        .ok_or_else(|| invalid("actions.workflow_ids"))?;
    if matches!(namespace, "noko" | "riela" | "vemna")
        && ["apple-", "kaiba-", "monja-"]
            .iter()
            .any(|prefix| slug.starts_with(prefix))
    {
        return Err(ManifestError::ExcludedWorkflowId);
    }
    if !valid_slug(namespace)
        || !valid_slug(slug)
        || (namespace != "noko" && reserved_name(namespace))
    {
        return Err(invalid("actions.workflow_ids"));
    }
    Ok(if matches!(namespace, "noko" | "riela" | "vemna") {
        slug
    } else {
        id
    })
}

fn unique_names<'a>(
    names: impl IntoIterator<Item = &'a str>,
    field: &'static str,
) -> Result<(), ManifestError> {
    let mut seen = HashSet::new();
    for name in names {
        if !valid_slug(name) {
            return Err(invalid(field));
        }
        if !seen.insert(name) {
            return Err(duplicate(field));
        }
    }
    Ok(())
}

fn valid_runtime_executable(executable: &Executable) -> Result<(), ManifestError> {
    // This packaged credential broker is standalone-only.
    if executable
        .as_path()
        .file_name()
        .is_some_and(|name| name == "noko-meta-marketing-trusted-head-broker")
    {
        return Err(ManifestError::InvalidExecutable);
    }
    Ok(())
}

pub(crate) fn reserved_name(value: &str) -> bool {
    ["apple", "kaiba", "monja"]
        .iter()
        .any(|prefix| value.starts_with(prefix))
        || ["noko", "all", "local"].contains(&value)
}

pub(super) fn valid_slug(value: &str) -> bool {
    value.len() <= 63
        && value.bytes().next().is_some_and(lowercase_or_digit)
        && value
            .bytes()
            .all(|byte| lowercase_or_digit(byte) || byte == b'-')
}

fn lowercase_or_digit(byte: u8) -> bool {
    byte.is_ascii_lowercase() || byte.is_ascii_digit()
}

fn identifier_token(value: &str) -> bool {
    !value.is_empty()
        && !value
            .chars()
            .any(|ch| ch.is_control() || ch.is_whitespace())
}

fn valid_args(args: &[String], field: &'static str) -> Result<(), ManifestError> {
    if args.iter().any(|arg| arg.contains('\0')) {
        return Err(invalid(field));
    }
    Ok(())
}

fn valid_scopes(scopes: &[String], field: &'static str) -> Result<(), ManifestError> {
    if scopes.iter().any(|value| !identifier_token(value)) {
        return Err(invalid(field));
    }
    Ok(())
}

fn valid_timeout(
    timeout: Option<u64>,
    maximum: u64,
    field: &'static str,
) -> Result<(), ManifestError> {
    if timeout.is_some_and(|seconds| !(1..=maximum).contains(&seconds)) {
        return Err(invalid(field));
    }
    Ok(())
}

fn invalid(field: &'static str) -> ManifestError {
    ManifestError::InvalidField { field }
}

fn duplicate(field: &'static str) -> ManifestError {
    ManifestError::Duplicate { field }
}

#[cfg(test)]
mod tests {
    use super::{ManifestError, workflow_slug};

    #[test]
    fn custom_namespace_allows_slugs_but_reserved_namespaces_remain_fenced() {
        for id in ["noko/apple-x", "riela/kaiba-x", "vemna/monja-x"] {
            assert_eq!(workflow_slug(id), Err(ManifestError::ExcludedWorkflowId));
        }
        for id in [
            "apple/x",
            "kaiba/x",
            "monja/x",
            "monjafoo/x",
            "kaiba-x/y",
            "apple-music/y",
            "all/x",
            "local/x",
        ] {
            assert!(workflow_slug(id).is_err(), "{id} must be rejected");
        }
        for id in ["foo/report", "foo/apple-x", "foo/kaiba-x", "foo/monja-x"] {
            assert_eq!(workflow_slug(id), Ok(id));
        }
        for id in ["noko/report", "riela/report", "vemna/report"] {
            assert_eq!(workflow_slug(id), Ok("report"));
        }
    }
}
