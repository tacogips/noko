//! Strict D20 TOML parsing and host compatibility checks.

mod validate;

use semver::Version;
use serde::{Deserialize, Serialize};
use thiserror::Error;

pub(crate) use validate::reserved_name;
pub use validate::{Executable, PluginId};

/// Manifest filename within each plugin root.
pub const MANIFEST_FILE: &str = "noko-plugin.toml";

/// Event subscription reserved for long-lived source streams.
pub const STREAM_EVENT: &str = "source.stream";

fn is_default<T: Default + PartialEq>(value: &T) -> bool {
    *value == T::default()
}

/// A structurally and semantically validated plugin manifest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct PluginManifest(ManifestFields);

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct ManifestFields {
    id: PluginId,
    name: String,
    version: Version,
    #[serde(skip_serializing_if = "Option::is_none")]
    min_noko_version: Option<Version>,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    platforms: Option<Vec<Platform>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    build: Vec<BuildHook>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    actions: Vec<Action>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    commands: Vec<Command>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    events: Vec<EventHook>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    startup: Vec<StartupHook>,
}

/// An operating system and target architecture supported by the plugin host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize, Serialize)]
pub enum Platform {
    #[serde(rename = "darwin-arm64", alias = "macos-arm64")]
    DarwinArm64,
    #[serde(rename = "darwin-x64", alias = "macos-x64")]
    DarwinX64,
    #[serde(rename = "linux-arm64")]
    LinuxArm64,
    #[serde(rename = "linux-x64")]
    LinuxX64,
}

/// The mandatory confinement backend for a declared action.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum SandboxMode {
    #[default]
    Auto,
    Seatbelt,
    Bubblewrap,
    Container,
}

/// An argv-only install or update build step.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct BuildHook {
    /// A plugin-relative executable or a tool selected by the host.
    pub command: Executable,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
}

/// A named workflow action with fixed executable and host scopes.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Action {
    pub name: String,
    pub executable: Executable,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub workflow_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_scopes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default)]
    pub sandbox: SandboxMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
}

impl Action {
    /// The deadline in seconds, defaulting to 120 seconds.
    pub fn effective_timeout_seconds(&self) -> u64 {
        self.timeout_seconds.unwrap_or(120)
    }
}

/// A CLI command with a fixed executable and argument prefix.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Command {
    pub name: String,
    pub executable: Executable,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_scopes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    /// Input handling declared by the command; absent means buffered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stdin: Option<CommandStdin>,
    /// Working directory access requested by the command; absent means read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd_access: Option<CommandCwdAccess>,
    /// Global flag grammar used to authorize subcommand paths.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_flags"
    )]
    pub flags: Option<Vec<CommandFlag>>,
}

/// Input mode requested by a plugin command.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CommandStdin {
    Buffered,
    Stream,
    Tty,
}

/// Working directory access requested by a plugin command.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CommandCwdAccess {
    Read,
    Write,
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

/// A declared global flag, without the leading `--`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct CommandFlag {
    pub name: String,
    pub takes_value: bool,
    #[serde(default)]
    pub repeatable: bool,
}

impl Command {
    /// The deadline in seconds, defaulting to the D23 model's 120 seconds.
    pub fn effective_timeout_seconds(&self) -> u64 {
        self.timeout_seconds.unwrap_or(120)
    }
}

/// Execution lifecycle for an event handler.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum EventMode {
    #[default]
    Oneshot,
    Stream,
}

/// Network permission granted to an event handler.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum NetworkGrant {
    #[default]
    None,
    Egress,
}

/// A handler for one or more declared host events.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct EventHook {
    pub name: String,
    pub on: Vec<String>,
    pub executable: Executable,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_scopes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    #[serde(default, skip_serializing_if = "is_default")]
    pub mode: EventMode,
    #[serde(default, skip_serializing_if = "is_default")]
    pub network: NetworkGrant,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub env: Vec<String>,
}

impl EventHook {
    /// The deadline in seconds, defaulting according to the execution mode.
    pub fn effective_timeout_seconds(&self) -> u64 {
        self.timeout_seconds.unwrap_or(match self.mode {
            EventMode::Oneshot => 120,
            EventMode::Stream => 3600,
        })
    }
}

/// A supervised background process declared by a plugin.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct StartupHook {
    pub name: String,
    pub executable: Executable,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_scopes: Vec<String>,
    #[serde(default)]
    pub restart_policy: RestartPolicy,
}

/// Restart behavior for a supervised startup process.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum RestartPolicy {
    #[default]
    Never,
    OnFailure,
    Always,
}

/// Manifest admission errors. Diagnostic locations do not echo manifest values.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum ManifestError {
    #[error("invalid plugin manifest TOML at byte {offset}")]
    InvalidToml { offset: usize },
    #[error("invalid or reserved plugin identifier")]
    InvalidPluginId,
    #[error("invalid plugin executable declaration")]
    InvalidExecutable,
    #[error("invalid plugin manifest field {field}")]
    InvalidField { field: &'static str },
    #[error("duplicate plugin manifest field {field}")]
    Duplicate { field: &'static str },
    #[error("excluded workflow identifier")]
    ExcludedWorkflowId,
    #[error("plugin does not support the host platform")]
    UnsupportedPlatform,
    #[error("host version is below the plugin's minimum")]
    UnsupportedHostVersion,
}

impl PluginManifest {
    /// Parse and validate manifest declarations without filesystem discovery or host environment.
    pub fn parse(input: &str) -> Result<Self, ManifestError> {
        let fields: ManifestFields =
            toml::from_str(input).map_err(|error: toml::de::Error| ManifestError::InvalidToml {
                offset: error.span().map_or(0, |span| span.start),
            })?;
        validate::validate(&fields)?;
        Ok(Self(fields))
    }

    /// Check the explicitly supplied host against the plugin's activation requirements.
    pub fn validate_for(
        &self,
        platform: Platform,
        host_version: &Version,
    ) -> Result<(), ManifestError> {
        if self
            .platforms()
            .is_some_and(|supported| !supported.contains(&platform))
        {
            return Err(ManifestError::UnsupportedPlatform);
        }
        if self
            .min_noko_version()
            .is_some_and(|minimum| host_version.cmp_precedence(minimum).is_lt())
        {
            return Err(ManifestError::UnsupportedHostVersion);
        }
        Ok(())
    }

    /// The stable identifier used for host storage and registration.
    pub fn id(&self) -> &PluginId {
        &self.0.id
    }

    /// Display name declared by the plugin.
    pub fn name(&self) -> &str {
        &self.0.name
    }

    /// Version of this plugin.
    pub fn version(&self) -> &Version {
        &self.0.version
    }

    /// Explicit minimum host version, if present.
    pub fn min_noko_version(&self) -> Option<&Version> {
        self.0.min_noko_version.as_ref()
    }

    /// Optional descriptive text.
    pub fn description(&self) -> Option<&str> {
        self.0.description.as_deref()
    }

    /// Explicit activation allowlist, or no platform restriction if omitted.
    pub fn platforms(&self) -> Option<&[Platform]> {
        self.0.platforms.as_deref()
    }

    /// Build steps in manifest order.
    pub fn build(&self) -> &[BuildHook] {
        &self.0.build
    }

    /// Named workflow actions.
    pub fn actions(&self) -> &[Action] {
        &self.0.actions
    }

    /// Commands declared for plugin execution.
    pub fn commands(&self) -> &[Command] {
        &self.0.commands
    }

    /// Whether this manifest opts into command execution.
    pub fn supports_commands(&self) -> bool {
        !self.0.commands.is_empty()
    }

    /// Subscribed event handlers.
    pub fn events(&self) -> &[EventHook] {
        &self.0.events
    }

    /// Startup processes.
    pub fn startup(&self) -> &[StartupHook] {
        &self.0.startup
    }
}

/// Whether final child arguments are permitted by the configured command denials.
///
/// Path rules require a declared global flag grammar; malformed or undeclared
/// leading flags fail closed. `argv` must include the manifest's fixed argument prefix.
pub fn command_allowed(command: &Command, argv: &[String], denials: &[String]) -> bool {
    let mut paths = Vec::new();
    for rule in denials {
        let parts: Vec<_> = rule.split_whitespace().collect();
        if parts.is_empty()
            || parts.join(" ") != *rule
            || parts.iter().any(|part| !validate::valid_slug(part))
        {
            return false;
        }
        if parts[0] == command.name {
            if parts.len() == 1 {
                return false;
            }
            paths.push(parts);
        }
    }
    if paths.is_empty() {
        return true;
    }
    let Some(flags) = &command.flags else {
        return false;
    };
    let mut seen = std::collections::HashSet::new();
    let mut index = 0;
    while let Some(arg) = argv.get(index) {
        if !arg.starts_with('-') {
            break;
        }
        let Some(raw) = arg.strip_prefix("--") else {
            return false;
        };
        let (name, inline) = raw
            .split_once('=')
            .map_or((raw, None), |(n, v)| (n, Some(v)));
        let Some(flag) = flags.iter().find(|flag| flag.name == name) else {
            return false;
        };
        if (!flag.repeatable && !seen.insert(name)) || (!flag.takes_value && inline.is_some()) {
            return false;
        }
        if flag.takes_value {
            if inline.is_some_and(str::is_empty) {
                return false;
            }
            if inline.is_none() {
                index += 1;
                if argv
                    .get(index)
                    .is_none_or(|v| v.is_empty() || v.starts_with('-'))
                {
                    return false;
                }
            }
        }
        index += 1;
    }
    let operation = &argv[index..];
    !paths.iter().any(|rule| {
        operation.len() >= rule.len() - 1
            && operation
                .iter()
                .zip(&rule[1..])
                .all(|(arg, part)| arg == part)
    })
}

/// Minimum tier needed by declared host scopes and working-directory access.
pub fn required_trust_tier<'a>(
    scopes: impl IntoIterator<Item = &'a str>,
    write_cwd: bool,
) -> Result<crate::registry::PluginTrustTier, ManifestError> {
    use crate::registry::PluginTrustTier;
    let mut tier = if write_cwd {
        PluginTrustTier::Write
    } else {
        PluginTrustTier::Read
    };
    for scope in scopes {
        let parts: Vec<_> = scope.split(':').collect();
        let needed = match parts.as_slice() {
            [resource, "read"] if !resource.is_empty() => PluginTrustTier::Read,
            [resource, "write"] if !resource.is_empty() => PluginTrustTier::Write,
            [resource, "emit", target] if !resource.is_empty() && !target.is_empty() => {
                PluginTrustTier::Emit
            }
            _ => {
                return Err(ManifestError::InvalidField {
                    field: "host_scopes",
                });
            }
        };
        tier = tier.max(needed);
    }
    Ok(tier)
}

impl PluginManifest {
    /// Minimum tier for all entry points in the manifest.
    pub fn required_trust_tier(&self) -> Result<crate::registry::PluginTrustTier, ManifestError> {
        let scopes = self
            .actions()
            .iter()
            .flat_map(|entry| &entry.host_scopes)
            .chain(self.commands().iter().flat_map(|entry| &entry.host_scopes))
            .chain(self.events().iter().flat_map(|entry| &entry.host_scopes))
            .chain(self.startup().iter().flat_map(|entry| &entry.host_scopes))
            .map(String::as_str);
        let write_cwd = self
            .commands()
            .iter()
            .any(|entry| entry.cwd_access == Some(CommandCwdAccess::Write));
        required_trust_tier(scopes, write_cwd)
    }
}
