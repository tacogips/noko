//! Runtime dependencies captured for command handlers.
use noko_sandbox::EnvMap;
use std::path::PathBuf;
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod apple;
#[path = "serve/autonomy.rs"]
pub mod autonomy;
pub mod bots;
mod chat;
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
pub(crate) mod parents;
pub(crate) mod plugin;
pub(crate) mod providers;
pub mod relevance;
pub(crate) mod serve;
pub(crate) mod session_store;
pub mod stores;
pub struct Composition {
    pub parity_overrides: noko_ai_agents::parity_overrides::ParityOverrides,
    pub env: EnvMap,
    pub home: PathBuf,
    pub cwd: PathBuf,
    pub app_root: PathBuf,
    pub executable: PathBuf,
}

impl Composition {
    #[cfg(target_os = "macos")]
    pub(crate) fn voice_helper_override(&self) -> Option<PathBuf> {
        #[cfg(all(feature = "voice-test-support", debug_assertions))]
        {
            self.env.get("NOKO_VOICE_HELPER_PATH").map(PathBuf::from)
        }
        #[cfg(not(all(feature = "voice-test-support", debug_assertions)))]
        {
            None
        }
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
