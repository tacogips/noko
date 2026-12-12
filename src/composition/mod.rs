//! Runtime dependencies captured for command handlers.
use noko_cliargs::config_paths::ConfigLocation;
use noko_sandbox::{DefaultContainerOverrides, EnvMap};
use std::path::PathBuf;
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod apple;
#[path = "serve/autonomy.rs"]
pub mod autonomy;
pub mod bots;
mod chat;
pub mod config;
pub mod drones;
pub mod env;
mod events;
pub(crate) mod events_dispatch;
pub(crate) mod execution;
pub(crate) mod execution_factory;
pub mod grants;
pub(crate) mod graphql_bundle;
pub(crate) mod hidden;
mod hook;
pub(crate) mod instances;
mod media;
pub mod mesh;
pub(crate) mod native_nodes;
pub mod package_sync;
pub(crate) mod parents;
pub(crate) mod plugin;
pub(crate) mod providers;
pub mod relevance;
pub(crate) mod serve;
pub(crate) mod session_store;
pub mod stores;

#[derive(Clone)]
pub struct Composition {
    pub parity_overrides: noko_ai_agents::parity_overrides::ParityOverrides,
    pub env: EnvMap,
    pub home: PathBuf,
    pub cwd: PathBuf,
    pub app_root: PathBuf,
    pub executable: PathBuf,
    pub config_location: ConfigLocation,
    pub config_admission: config::ConfigAdmission,
}

impl Composition {
    /// Construct a `Composition` from explicit parts, resolving `config_location` and
    /// `config_admission` via Stage A/B against `home` and `env`.
    #[must_use]
    pub fn from_parts(
        parity_overrides: noko_ai_agents::parity_overrides::ParityOverrides,
        env: EnvMap,
        home: PathBuf,
        cwd: PathBuf,
        app_root: PathBuf,
        executable: PathBuf,
    ) -> Self {
        let (config_location, config_admission) = env::resolve_config_for_parts(&home, &env);
        Self {
            parity_overrides,
            env,
            home,
            cwd,
            app_root,
            executable,
            config_location,
            config_admission,
        }
    }

    /// Resolved Stage A configuration file location.
    #[must_use]
    pub fn config_location(&self) -> &ConfigLocation {
        &self.config_location
    }

    /// Stage B configuration admission state.
    #[must_use]
    pub fn config_admission(&self) -> &config::ConfigAdmission {
        &self.config_admission
    }

    /// Admitted runtime configuration, failing closed on Stage B admission errors.
    pub fn runtime_config(&self) -> Result<&config::RuntimeConfig, config::ConfigAdmissionError> {
        self.config_admission.runtime_config()
    }

    /// Configured `[tools].git_executable` override from `config.toml`.
    pub fn git_executable(&self) -> Result<Option<PathBuf>, config::ConfigAdmissionError> {
        Ok(self.runtime_config()?.paths.git_executable.clone())
    }

    /// Configured `[sandbox.default_container]` overrides from `config.toml`.
    pub fn default_container_overrides(
        &self,
    ) -> Result<DefaultContainerOverrides, config::ConfigAdmissionError> {
        Ok(self.runtime_config()?.default_container_overrides())
    }

    /// Configured `[tools].voice_helper_path` override from `config.toml`.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    pub(crate) fn voice_helper_override(&self) -> Option<PathBuf> {
        self.runtime_config()
            .ok()
            .and_then(|cfg| cfg.paths.voice_helper_path.clone())
    }

    /// Build the runtime clock used by local stores.
    pub fn clock(&self) -> std::sync::Arc<dyn noko_clock::Clock> {
        std::sync::Arc::new(noko_clock::SystemClock)
    }

    /// Build a redactor using the captured environment.
    pub fn redactor(&self) -> noko_redact::Redactor {
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_env_values(self.env.values().cloned());
        redactor
    }
}
