//! Serve composition and lifecycle.
use super::Composition;
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;
mod application;
mod control;
mod sockets;
pub(crate) use control::ServeState;
mod http;
mod lifecycle;

pub(crate) struct ServeOptions {
    pub host: String,
    pub port: u16,
    pub server_name: Option<String>,
    pub web_root: Option<PathBuf>,
    pub session_store: Option<PathBuf>,
    pub working_dir: Option<PathBuf>,
    pub event_runtime_environment: std::collections::BTreeMap<String, String>,
    pub event_runtime_stdin: bool,
    pub event_serve_plugins:
        Option<std::sync::Arc<std::sync::OnceLock<super::execution::host_overrides::ServePlugins>>>,
    pub events: Option<(
        noko_events::validate::ValidatedConfig,
        std::sync::Arc<dyn noko_events::EventDispatcher>,
    )>,
}
impl Default for ServeOptions {
    fn default() -> Self {
        Self {
            host: "127.0.0.1".into(),
            port: 8787,
            server_name: None,
            web_root: None,
            session_store: None,
            working_dir: None,
            event_runtime_environment: Default::default(),
            event_runtime_stdin: false,
            event_serve_plugins: None,
            events: None,
        }
    }
}
pub(crate) async fn run(
    ctx: &Composition,
    options: ServeOptions,
    cancel: CancellationToken,
) -> Result<(), String> {
    lifecycle::run(ctx, options, cancel).await
}
pub(crate) async fn probe(ctx: &Composition, operation: &str) -> Result<(), String> {
    http::probe(ctx, operation).await
}
