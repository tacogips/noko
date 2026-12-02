//! Runtime dependencies captured for command handlers.
use noko_sandbox::EnvMap;
use std::path::PathBuf;
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod apple;
mod chat;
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
pub(crate) mod native_nodes;
pub(crate) mod providers;
pub(crate) mod serve;
pub(crate) mod session_store;
pub struct Composition {
    pub env: EnvMap,
    pub home: PathBuf,
    pub cwd: PathBuf,
    pub app_root: PathBuf,
    pub executable: PathBuf,
}
