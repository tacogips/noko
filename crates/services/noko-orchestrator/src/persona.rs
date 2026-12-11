//! Main bot persona configuration.
use std::{io::Write, path::Path, str::FromStr};

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Errors loading or validating a persona.
#[derive(Debug, Error)]
pub enum PersonaError {
    #[error("persona filesystem error: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("persona I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("persona is not UTF-8: {0}")]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("invalid persona TOML: {0}")]
    Toml(#[from] noko_workflow::decode::DecodeError),
    #[error("invalid persona: {0}")]
    Invalid(String),
}

/// Main bot identity, routing defaults, and authorization preferences.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "PersonaInput")]
pub struct Persona {
    pub name: String,
    pub system_prompt: String,
    pub default_vendor: String,
    pub default_model: String,
    pub auto_generate_readonly: bool,
    pub auto_approve_registered_mutations: bool,
    pub auto_approve_archetype_mutations: bool,
    pub allow_generation: bool,
    pub context_window_tokens: u64,
    pub router_timeout_s: u64,
    pub max_concurrent_drones: usize,
    pub wait_user_timeout_s: u64,
    pub escalation_channels: Vec<String>,
}

#[derive(Deserialize)]
#[serde(default, deny_unknown_fields)]
struct PersonaInput {
    name: String,
    system_prompt: String,
    default_vendor: String,
    default_model: String,
    auto_generate_readonly: bool,
    auto_approve_registered_mutations: bool,
    auto_approve_archetype_mutations: bool,
    allow_generation: bool,
    context_window_tokens: u64,
    router_timeout_s: u64,
    max_concurrent_drones: usize,
    wait_user_timeout_s: u64,
    escalation_channels: Vec<String>,
}

impl Default for Persona {
    fn default() -> Self {
        Self {
            name: "Main Bot".into(),
            system_prompt: String::new(),
            default_vendor: "codex".into(),
            default_model: String::new(),
            auto_generate_readonly: true,
            auto_approve_registered_mutations: true,
            auto_approve_archetype_mutations: false,
            allow_generation: true,
            context_window_tokens: 200_000,
            router_timeout_s: 120,
            max_concurrent_drones: 8,
            wait_user_timeout_s: 86_400,
            escalation_channels: vec!["cli".into()],
        }
    }
}

impl Default for PersonaInput {
    fn default() -> Self {
        let p = Persona::default();
        Self {
            name: p.name,
            system_prompt: p.system_prompt,
            default_vendor: p.default_vendor,
            default_model: p.default_model,
            auto_generate_readonly: p.auto_generate_readonly,
            auto_approve_registered_mutations: p.auto_approve_registered_mutations,
            auto_approve_archetype_mutations: p.auto_approve_archetype_mutations,
            allow_generation: p.allow_generation,
            context_window_tokens: p.context_window_tokens,
            router_timeout_s: p.router_timeout_s,
            max_concurrent_drones: p.max_concurrent_drones,
            wait_user_timeout_s: p.wait_user_timeout_s,
            escalation_channels: p.escalation_channels,
        }
    }
}

impl TryFrom<PersonaInput> for Persona {
    type Error = String;
    fn try_from(p: PersonaInput) -> Result<Self, Self::Error> {
        if p.system_prompt.len() > 8192 {
            return Err("system_prompt exceeds 8192 bytes".into());
        }
        if !noko_modelcatalog::ExecutionBackend::ALL
            .iter()
            .any(|backend| backend.id() == p.default_vendor)
        {
            return Err("unsupported default_vendor".into());
        }
        if p.escalation_channels.iter().any(|channel| channel != "cli") {
            return Err("unsupported escalation channel in this build".into());
        }
        Ok(Self {
            name: p.name,
            system_prompt: p.system_prompt,
            default_vendor: p.default_vendor,
            default_model: p.default_model,
            auto_generate_readonly: p.auto_generate_readonly,
            auto_approve_registered_mutations: p.auto_approve_registered_mutations,
            auto_approve_archetype_mutations: p.auto_approve_archetype_mutations,
            allow_generation: p.allow_generation,
            context_window_tokens: p.context_window_tokens,
            router_timeout_s: p.router_timeout_s,
            max_concurrent_drones: p.max_concurrent_drones,
            wait_user_timeout_s: p.wait_user_timeout_s,
            escalation_channels: p.escalation_channels,
        })
    }
}

impl FromStr for Persona {
    type Err = PersonaError;
    fn from_str(input: &str) -> Result<Self, Self::Err> {
        let value = noko_workflow::decode::decode_authored_toml(input)?;
        serde_json::from_value(value).map_err(|e| PersonaError::Invalid(e.to_string()))
    }
}

impl Persona {
    /// Read a persona without following a symbolic link.
    pub fn load(path: impl AsRef<Path>) -> Result<Self, PersonaError> {
        let bytes = noko_fsafe::read_private(
            path.as_ref(),
            1024 * 1024,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: false,
                allowed_perm: None,
            },
        )?;
        String::from_utf8(bytes)?.parse()
    }

    /// Create a default persona with owner-only permissions; never overwrite a file.
    pub fn write_default(path: impl AsRef<Path>) -> Result<(), PersonaError> {
        #[cfg(unix)]
        use std::os::unix::fs::OpenOptionsExt;
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        options.mode(0o600);
        let mut file = options.open(path)?;
        file.write_all(b"# Main bot persona; omitted fields use defaults.\n")?;
        Ok(())
    }
}
