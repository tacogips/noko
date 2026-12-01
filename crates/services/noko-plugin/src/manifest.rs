//! Strict D20 TOML parsing and host compatibility checks.

mod validate;

use semver::Version;
use serde::{Deserialize, Serialize};
use thiserror::Error;

pub use validate::{Executable, PluginId};

/// Manifest filename within each plugin root.
pub const MANIFEST_FILE: &str = "noko-plugin.toml";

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
}

impl Command {
    /// The deadline in seconds, defaulting to the D23 model's 120 seconds.
    pub fn effective_timeout_seconds(&self) -> u64 {
        self.timeout_seconds.unwrap_or(120)
    }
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
