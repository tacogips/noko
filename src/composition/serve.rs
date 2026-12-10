//! Serve composition and lifecycle.
mod tui_http;
mod tui_monitor;
mod tui_plugin;
use super::Composition;
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;
mod application;
mod autonomy_admission;
mod autonomy_outbox;
#[cfg(test)]
mod autonomy_runtime;
#[cfg(test)]
mod autonomy_serve_tests;
#[cfg(test)]
mod autonomy_synthetic;
pub(crate) mod control;
mod sockets;
pub(crate) use control::ServeState;
mod http;
pub(crate) mod lifecycle;
pub(crate) mod standalone;

#[derive(Clone, Copy)]
pub(crate) struct MonitorTimings {
    pub poll: std::time::Duration,
    pub reattach_backoff: std::time::Duration,
    pub ownership_retry: std::time::Duration,
    pub drain_timeout: std::time::Duration,
    pub drain_poll: std::time::Duration,
}

impl Default for MonitorTimings {
    fn default() -> Self {
        Self {
            poll: std::time::Duration::from_secs(2),
            reattach_backoff: std::time::Duration::from_secs(30),
            ownership_retry: std::time::Duration::from_secs(2),
            drain_timeout: std::time::Duration::from_secs(30),
            drain_poll: std::time::Duration::from_millis(100),
        }
    }
}

pub(crate) struct ServeOptions {
    pub ready: Option<tokio::sync::oneshot::Sender<()>>,
    #[cfg(test)]
    pub synthetic_autonomy_hosts: bool,
    pub monitor_timings: MonitorTimings,
    pub host: String,
    pub profile: String,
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
            ready: None,
            #[cfg(test)]
            synthetic_autonomy_hosts: false,
            monitor_timings: MonitorTimings::default(),
            host: "127.0.0.1".into(),
            profile: "default".into(),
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
    let pool_ceiling = autonomy_config(ctx)?;
    let enabled = autonomy_admission::resolve(ctx, pool_ceiling.as_ref(), None, None)
        .map_err(|error| error.to_string())?;
    #[cfg(test)]
    let inject_hosts = options.synthetic_autonomy_hosts;
    #[cfg(not(test))]
    let inject_hosts = false;
    if !enabled.is_empty() && !inject_hosts {
        return Err(autonomy_admission::AdmissionError::AutonomyNotAvailable.to_string());
    }
    let mut task_store = super::stores::open_tasks(ctx).map_err(|error| error.to_string())?;
    let topic_outboxes =
        autonomy_outbox::create_topic_outboxes::<super::autonomy::AutonomyCompletion>(
            &mut task_store,
            enabled.iter().map(|(topic, _)| topic.id.clone()),
        )
        .map_err(|error| error.to_string())?;
    let host_cancel = cancel.child_token();
    let mut handoff = control::HandoffService::new(ctx.app_root.clone(), ctx.redactor());
    handoff.env = ctx.env.clone();
    let handoff = std::sync::Arc::new(handoff);
    let config = bots_config(ctx)?;
    #[cfg_attr(not(test), allow(unused_mut))]
    let mut host = if config.0 || !enabled.is_empty() {
        Some(
            super::bots::BotHost::start_with_scenario_and_handoff(
                ctx,
                None,
                super::bots::HostMode::Persistent,
                host_cancel.clone(),
                None,
                config.1,
                Some(handoff.registry.clone()),
            )
            .await
            .map_err(|e| e.to_string())?,
        )
    } else {
        None
    };
    #[cfg(test)]
    let runtimes = autonomy_runtime::construct(
        ctx,
        enabled,
        std::sync::Arc::new(task_store),
        host.as_mut().and_then(|host| host.take_topic_coordinator()),
        topic_outboxes,
    )?;
    #[cfg(not(test))]
    let runtimes = {
        let _ = topic_outboxes;
        Vec::new()
    };
    let marker = ctx.app_root.join("bot/host.mode");
    if host.is_some() {
        let marker_result = (|| -> Result<(), String> {
            let clock = ctx.clock();
            let db = noko_orchestrator::db::open(
                &ctx.app_root.join("bot/orchestrator.sqlite"),
                clock.as_ref(),
            )
            .map_err(|e| e.to_string())?;
            let host_id: String = db
                .connection()
                .query_row("SELECT host_id FROM bot_host_lease", [], |row| row.get(0))
                .map_err(|e| e.to_string())?;
            noko_fsafe::write_private(&marker, host_id.as_bytes()).map_err(|e| e.to_string())
        })();
        if let Err(error) = marker_result {
            host_cancel.cancel();
            if let Some(host) = host {
                let _ = host.join().await;
            }
            return Err(error);
        }
    }
    let result = super::autonomy::AutonomyRuntime::run_managed(
        runtimes,
        std::time::Duration::from_secs(1),
        cancel.clone(),
        lifecycle::run(ctx, options, cancel, handoff),
    )
    .await;
    if host.is_some() {
        let _ = std::fs::remove_file(marker);
    }
    host_cancel.cancel();
    if let Some(host) = host {
        host.join().await.map_err(|e| e.to_string())?;
    }
    result
}
pub(crate) async fn probe(ctx: &Composition, operation: &str) -> Result<(), String> {
    http::probe(ctx, operation).await
}

pub(super) fn bots_config(ctx: &Composition) -> Result<(bool, Option<PathBuf>), String> {
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes =
        match noko_fsafe::read_private(&ctx.home.join(".noko/config.toml"), 1024 * 1024, &check) {
            Ok(bytes) => bytes,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok((false, None));
            }
            Err(e) => return Err(e.to_string()),
        };
    let text = std::str::from_utf8(&bytes).map_err(|e| e.to_string())?;
    let config: toml::Value = toml::from_str(text).map_err(|e: toml::de::Error| e.to_string())?;
    let Some(bots) = config.get("bots") else {
        return Ok((false, None));
    };
    let bots = bots.as_table().ok_or("invalid bots config")?;
    let enabled = bots
        .get("enabled")
        .map(|value| value.as_bool().ok_or("invalid bots enabled value"))
        .transpose()?
        .unwrap_or(false);
    let scenario = bots
        .get("mock_scenario")
        .map(|value| {
            value
                .as_str()
                .ok_or("invalid bots mock_scenario value")
                .map(|path| {
                    let path = PathBuf::from(path);
                    if path.is_absolute() {
                        path
                    } else {
                        ctx.cwd.join(path)
                    }
                })
        })
        .transpose()?;
    Ok((enabled, scenario))
}

/// Read the host ceiling independently of the bot host configuration.
fn autonomy_config(
    ctx: &Composition,
) -> Result<Option<noko_workflow::model::AutonomousPoolConfig>, String> {
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes =
        match noko_fsafe::read_private(&ctx.home.join(".noko/config.toml"), 1024 * 1024, &check) {
            Ok(bytes) => bytes,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(None);
            }
            Err(error) => return Err(error.to_string()),
        };
    let text = std::str::from_utf8(&bytes).map_err(|error| error.to_string())?;
    let config: toml::Value =
        toml::from_str(text).map_err(|error: toml::de::Error| error.to_string())?;
    config
        .get("autonomousPool")
        .cloned()
        .map(|value| {
            let pool: noko_workflow::model::AutonomousPoolConfig = value
                .try_into()
                .map_err(|error: toml::de::Error| error.to_string())?;
            pool.validate().map_err(str::to_string)?;
            Ok(pool)
        })
        .transpose()
}
