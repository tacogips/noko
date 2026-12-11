//! Typed, strictly decoded declarative plugin metadata.

use crate::error::{DecodeError, elements, object_keys};
use noko_registry::PluginActionBinding;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{path::PathBuf, sync::OnceLock};

/// Plugin package metadata. Optional values retain their presence for canonical encoding.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PluginManifest {
    pub id: String,
    pub name: String,
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub min_noko_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platforms: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<Vec<BuildStep>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actions: Option<Vec<Action>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commands: Option<Vec<Command>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub events: Option<Vec<Event>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startup: Option<Vec<Startup>>,
}

/// An installation build step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuildStep {
    pub command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
}

/// A fixed executable and its declared workflow and host bindings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Action {
    pub name: String,
    pub executable: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflow_ids: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_scopes: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sandbox: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
}

/// A fixed executable exposed as a CLI command.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Command {
    pub name: String,
    pub executable: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_scopes: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_flags"
    )]
    pub flags: Option<Vec<CommandFlag>>,
}

/// A declared command flag, without the leading dashes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CommandFlag {
    pub name: String,
    pub takes_value: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repeatable: Option<bool>,
}

fn deserialize_flags<'de, D>(deserializer: D) -> Result<Option<Vec<CommandFlag>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct EmptyFlag {}
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum FlagEntry {
        Flag(CommandFlag),
        Empty(EmptyFlag),
    }
    let entries = Vec::<FlagEntry>::deserialize(deserializer)?;
    if matches!(entries.as_slice(), [FlagEntry::Empty(_)]) {
        return Ok(Some(Vec::new()));
    }
    entries
        .into_iter()
        .map(|entry| match entry {
            FlagEntry::Flag(flag) => Ok(flag),
            FlagEntry::Empty(_) => Err(serde::de::Error::custom(
                "an empty flags table must be the only entry",
            )),
        })
        .collect::<Result<Vec<_>, _>>()
        .map(Some)
}

/// A host event handler.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Event {
    pub name: String,
    pub on: Vec<String>,
    pub executable: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_scopes: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env: Option<Vec<String>>,
}

/// A host-supervised startup process.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Startup {
    pub name: String,
    pub executable: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_scopes: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub restart_policy: Option<String>,
}

pub(crate) fn valid_name(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 63
        && value
            .bytes()
            .next()
            .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && value
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

pub(crate) fn valid_plugin_id(value: &str) -> bool {
    valid_name(value)
        && !["apple", "kaiba", "monja"]
            .iter()
            .any(|p| value.starts_with(p))
        && !["noko", "all", "local"].contains(&value)
}

impl PluginManifest {
    /// Decode TOML, rejecting unknown and duplicate keys.
    pub fn decode(input: &str) -> Result<Self, DecodeError> {
        let raw: toml::Value =
            toml::from_str(input).map_err(|error| DecodeError::Invalid(error.to_string()))?;
        let keys =
            serde_json::to_value(&raw).map_err(|error| DecodeError::Invalid(error.to_string()))?;
        plugin_keys(&keys)?;
        let manifest: Self = raw
            .try_into()
            .map_err(|error: toml::de::Error| DecodeError::Invalid(error.to_string()))?;
        manifest
            .validate()
            .map_err(|reason| DecodeError::Invalid(reason.into()))?;
        Ok(manifest)
    }

    pub fn canonical_metadata(&self) -> Result<Value, serde_json::Error> {
        let mut value = serde_json::to_value(self)?;
        value.sort_all_objects();
        Ok(value)
    }

    /// Validate package metadata and the security-sensitive action bindings.
    pub fn validate(&self) -> Result<(), &'static str> {
        use std::collections::HashSet;
        fn valid_executable(value: &str) -> bool {
            noko_fsafe::valid_rel(value)
                && !value.chars().any(char::is_control)
                && !value.contains(['\\', ':'])
        }
        if !valid_plugin_id(&self.id) {
            return Err("invalid or reserved plugin id");
        }
        if self.name.trim().is_empty()
            || self.name.len() > 128
            || self.name.chars().any(char::is_control)
            || !valid_semver(&self.version)
            || self
                .min_noko_version
                .as_deref()
                .is_some_and(|version| !valid_semver(version))
        {
            return Err("invalid plugin name or version");
        }
        if self.platforms.as_ref().is_some_and(|platforms| {
            platforms.is_empty()
                || platforms.iter().any(|tag| {
                    !matches!(
                        tag.as_str(),
                        "darwin-arm64"
                            | "darwin-x64"
                            | "macos-arm64"
                            | "macos-x64"
                            | "linux-arm64"
                            | "linux-x64"
                    )
                })
        }) {
            return Err("invalid platforms");
        }
        for build in self.build.as_deref().unwrap_or_default() {
            if !valid_executable(&build.command)
                || !valid_args(build.args.as_deref())
                || build
                    .timeout_seconds
                    .is_some_and(|n| !(1..=1800).contains(&n))
            {
                return Err("invalid build step");
            }
        }
        let mut names = HashSet::new();
        let mut workflows = HashSet::new();
        for action in self.actions.as_deref().unwrap_or_default() {
            if !valid_name(&action.name)
                || !names.insert(&action.name)
                || !valid_executable(&action.executable)
                || !valid_args(action.args.as_deref())
                || !valid_scopes(action.host_scopes.as_deref())
                || action
                    .timeout_seconds
                    .is_some_and(|n| !(1..=3600).contains(&n))
                || action
                    .sandbox
                    .as_deref()
                    .is_some_and(|s| !["auto", "container", "seatbelt", "bubblewrap"].contains(&s))
            {
                return Err("invalid action");
            }
            for id in action.workflow_ids.as_deref().unwrap_or_default() {
                let Some((namespace, slug)) = id.split_once('/') else {
                    return Err("invalid workflow id");
                };
                if !["noko", "riela"].contains(&namespace)
                    || !valid_name(slug)
                    || slug.starts_with("apple-")
                    || (namespace == "riela"
                        && ["calendar-", "event-"]
                            .iter()
                            .any(|prefix| slug.starts_with(prefix)))
                    || !workflows.insert(id)
                {
                    return Err("invalid or duplicate workflow id");
                }
            }
        }
        names.clear();
        for command in self.commands.as_deref().unwrap_or_default() {
            let mut flags = HashSet::new();
            if !valid_name(&command.name)
                || ["apple", "kaiba", "monja"]
                    .iter()
                    .any(|p| command.name.starts_with(p))
                || ["noko", "all", "local"].contains(&command.name.as_str())
                || !names.insert(&command.name)
                || !(valid_executable(&command.executable)
                    || is_shipped_executable_name(&command.executable))
                || !valid_args(command.args.as_deref())
                || !valid_scopes(command.host_scopes.as_deref())
                || command
                    .timeout_seconds
                    .is_some_and(|n| !(1..=3600).contains(&n))
                || command
                    .description
                    .as_ref()
                    .is_some_and(|s| s.len() > 512 || s.chars().any(char::is_control))
                || command
                    .flags
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .any(|flag| !valid_name(&flag.name) || !flags.insert(&flag.name))
            {
                return Err("invalid command");
            }
        }
        names.clear();
        for event in self.events.as_deref().unwrap_or_default() {
            if !valid_name(&event.name)
                || !names.insert(&event.name)
                || !valid_executable(&event.executable)
                || !valid_args(event.args.as_deref())
                || !valid_scopes(event.host_scopes.as_deref())
                || event.on.is_empty()
                || event
                    .on
                    .iter()
                    .any(|name| name.is_empty() || name.chars().any(char::is_control))
            {
                return Err("invalid event");
            }
            let stream = match event.mode.as_deref() {
                None | Some("oneshot") => false,
                Some("stream") => true,
                Some(_) => return Err("invalid events.mode"),
            };
            if event
                .network
                .as_deref()
                .is_some_and(|n| !["none", "egress"].contains(&n))
            {
                return Err("invalid events.network");
            }
            if (stream && event.on.as_slice() != ["source.stream"])
                || (!stream && event.on.iter().any(|name| name == "source.stream"))
            {
                return Err("invalid events.on");
            }
            let max_timeout = if stream { 86400 } else { 3600 };
            if event
                .timeout_seconds
                .is_some_and(|n| !(1..=max_timeout).contains(&n))
            {
                return Err("invalid events.timeout_seconds");
            }
            let mut env_names = HashSet::new();
            let env = event.env.as_deref().unwrap_or_default();
            if env.len() > 32
                || env
                    .iter()
                    .any(|name| !granted_env_name_allowed(name) || !env_names.insert(name))
            {
                return Err("invalid events.env");
            }
        }
        names.clear();
        for startup in self.startup.as_deref().unwrap_or_default() {
            if !valid_name(&startup.name)
                || !names.insert(&startup.name)
                || !valid_executable(&startup.executable)
                || !valid_args(startup.args.as_deref())
                || !valid_scopes(startup.host_scopes.as_deref())
                || startup
                    .restart_policy
                    .as_deref()
                    .is_some_and(|s| !["never", "on-failure", "always"].contains(&s))
            {
                return Err("invalid startup");
            }
        }
        Ok(())
    }

    /// Validate and convert plugin actions into registry-owned bindings.
    pub fn action_bindings(&self) -> Result<Vec<PluginActionBinding>, &'static str> {
        self.validate()?;
        Ok(self
            .actions
            .as_deref()
            .unwrap_or_default()
            .iter()
            .map(|action| PluginActionBinding {
                plugin_id: self.id.clone(),
                action_name: action.name.clone(),
                workflow_ids: action.workflow_ids.clone().unwrap_or_default(),
                pinned_executable: PathBuf::from(&action.executable),
                host_scopes: action.host_scopes.clone().unwrap_or_default(),
            })
            .collect())
    }
}

/// Identify a bare shipped binary reference. The host must resolve it against
/// its trusted binary catalog without consulting the package directory or PATH.
pub fn is_shipped_executable_name(executable: &str) -> bool {
    executable.strip_prefix("noko-").is_some_and(|name| {
        name.split('-').all(|part| {
            !part.is_empty()
                && part
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
        })
    })
}

fn valid_semver(version: &str) -> bool {
    static PATTERN: OnceLock<regex::Regex> = OnceLock::new();
    let pattern = PATTERN.get_or_init(|| {
        regex::Regex::new(
            r"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z",
        )
        .expect("valid semantic version pattern")
    });
    pattern.captures(version).is_some_and(|captures| {
        captures.get(4).is_none_or(|pre| {
            pre.as_str().split('.').all(|identifier| {
                identifier.len() <= 1
                    || !identifier.starts_with('0')
                    || !identifier.bytes().all(|byte| byte.is_ascii_digit())
            })
        })
    })
}

#[path = "../../../services/noko-sandbox/src/grant_name.rs"]
mod grant_name;
use grant_name::granted_environment_name_allowed as granted_env_name_allowed;

fn valid_args(values: Option<&[String]>) -> bool {
    values
        .unwrap_or_default()
        .iter()
        .all(|value| !value.contains('\0'))
}

fn valid_scopes(values: Option<&[String]>) -> bool {
    values.unwrap_or_default().iter().all(|value| {
        !value.is_empty()
            && !value
                .chars()
                .any(|ch| ch.is_control() || ch.is_whitespace())
    })
}

fn plugin_keys(value: &Value) -> Result<(), DecodeError> {
    object_keys(
        value,
        "/",
        &[
            "id",
            "name",
            "version",
            "min_noko_version",
            "description",
            "platforms",
            "build",
            "actions",
            "commands",
            "events",
            "startup",
        ],
    )?;
    elements(value, "build", "", |entry, path| {
        object_keys(entry, path, &["command", "args", "timeout_seconds"])
    })?;
    elements(value, "actions", "", |entry, path| {
        object_keys(
            entry,
            path,
            &[
                "name",
                "executable",
                "args",
                "workflow_ids",
                "host_scopes",
                "description",
                "sandbox",
                "timeout_seconds",
            ],
        )
    })?;
    elements(value, "commands", "", |entry, path| {
        object_keys(
            entry,
            path,
            &[
                "name",
                "executable",
                "args",
                "description",
                "host_scopes",
                "timeout_seconds",
                "flags",
            ],
        )?;
        elements(entry, "flags", path, |flag, path| {
            object_keys(flag, path, &["name", "takes_value", "repeatable"])
        })
    })?;
    elements(value, "events", "", |entry, path| {
        object_keys(
            entry,
            path,
            &[
                "name",
                "on",
                "executable",
                "args",
                "host_scopes",
                "timeout_seconds",
                "mode",
                "network",
                "env",
            ],
        )
    })?;
    elements(value, "startup", "", |entry, path| {
        object_keys(
            entry,
            path,
            &[
                "name",
                "executable",
                "args",
                "host_scopes",
                "restart_policy",
            ],
        )
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::PluginManifest;

    const VALID: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "list"
executable = "bin/list"
workflow_ids = ["noko/fixture-list"]
host_scopes = ["read"]
"#;

    #[test]
    fn plugin_bindings_preserve_pins_and_reject_unsafe_executable() {
        let mut manifest = PluginManifest::decode(VALID).unwrap();
        let bindings = manifest.action_bindings().unwrap();
        assert_eq!(bindings.len(), 1);
        assert_eq!(bindings[0].plugin_id, "fixture");
        assert_eq!(
            bindings[0].pinned_executable,
            std::path::Path::new("bin/list")
        );
        assert_eq!(bindings[0].workflow_ids, ["noko/fixture-list"]);
        assert_eq!(bindings[0].host_scopes, ["read"]);
        manifest.actions.as_mut().unwrap()[0].executable = "../escape".into();
        assert!(manifest.action_bindings().is_err());
    }

    #[test]
    fn strict_toml_rejects_unknown_and_duplicate_keys() {
        assert!(PluginManifest::decode(&format!("{VALID}\nunknown = true\n")).is_err());
        assert!(
            PluginManifest::decode("id = 'a'\nid = 'b'\nname = 'A'\nversion = '1.0.0'\n").is_err()
        );
    }
}
