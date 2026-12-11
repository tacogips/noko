//! Supervision of the server transports and optional event sources.
#[path = "monitor_discovery.rs"]
pub(super) mod monitor_discovery;
#[path = "monitor_owner.rs"]
mod monitor_owner;
#[path = "monitor_resume.rs"]
pub(crate) mod monitor_resume;
#[path = "monitor_supervisor.rs"]
mod monitor_supervisor;
#[path = "monitor_target.rs"]
pub(super) mod monitor_target;

use super::{ServeOptions, control, sockets};
use crate::composition::{Composition, events};
use noko_app_core::{
    paths::HostPaths,
    supervisor::{RestartPolicy, Supervisor},
};
use noko_plugin::invocation::PluginInvocationRegistry;
use noko_server::{ConnectionLimits, HttpApplication};
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

pub(super) struct ServeLifecycle {
    supervisor: Supervisor,
    cancel: CancellationToken,
    handoff: Arc<control::HandoffService>,
}

struct ServeTransport {
    probe_token: Option<String>,
    application: Arc<HttpApplication>,
    listener: tokio::net::TcpListener,
    monitor_store: Arc<noko_store_sqlite::SqliteStore>,
    resume_rx: tokio::sync::mpsc::UnboundedReceiver<String>,
    monitor_notifier: Arc<monitor_resume::ResumeNotifier>,
}

pub(super) async fn run(
    ctx: &Composition,
    mut options: ServeOptions,
    cancel: CancellationToken,
    handoff: Arc<control::HandoffService>,
) -> Result<(), String> {
    let normalized = normalize_context(ctx)?;
    let original_ctx = ctx;
    let ctx = &normalized;
    let paths = HostPaths {
        app_root: ctx.app_root.clone(),
    };
    ensure_layout(&paths)?;
    let mut address =
        noko_server::bind_address(&options.host, options.port.max(1)).map_err(|e| e.to_string())?;
    address.set_port(options.port);
    let listener = tokio::net::TcpListener::bind(address)
        .await
        .map_err(|e| e.to_string())?;
    let bound = listener.local_addr().map_err(|e| e.to_string())?;
    options.host = bound.ip().to_string();
    options.port = bound.port();
    let probe_token = if bound.ip().is_loopback() || bound.ip().is_unspecified() {
        Some(String::from_utf8(noko_server::mint_csrf_token()?).map_err(|e| e.to_string())?)
    } else {
        None
    };
    let registry = PluginInvocationRegistry::new();
    let (resume_tx, resume_rx) = tokio::sync::mpsc::unbounded_channel();
    let (application, monitor_store, monitor_notifier) = build_application(
        ctx,
        &options,
        &registry,
        cancel.clone(),
        resume_tx,
        handoff.clone(),
        probe_token.clone(),
    )
    .await?;
    let supervisor =
        Supervisor::new(paths.logs_dir(), ctx.redactor()).map_err(|e| e.to_string())?;
    let mut lifecycle = ServeLifecycle {
        supervisor,
        cancel,
        handoff,
    };
    lifecycle
        .serve(
            ctx,
            original_ctx,
            options,
            paths,
            registry,
            ServeTransport {
                probe_token,
                application,
                listener,
                monitor_store,
                resume_rx,
                monitor_notifier,
            },
        )
        .await
}

pub(super) fn normalize_context(ctx: &Composition) -> Result<Composition, String> {
    // HOME may contain a platform-owned alias such as macOS /var. Resolve the
    // existing home before creating private descendants; never resolve the new
    // socket or application directories through a symlink.
    let home = ctx.home.canonicalize().map_err(|e| e.to_string())?;
    let relative_root = ctx
        .app_root
        .strip_prefix(&ctx.home)
        .map_err(|_| "application root is outside home".to_owned())?;
    Ok(Composition {
        parity_overrides: ctx.parity_overrides.clone(),
        env: ctx.env.clone(),
        home: home.clone(),
        cwd: ctx.cwd.clone(),
        app_root: home.join(relative_root),
        executable: ctx.executable.clone(),
    })
}

// Keep directory validation on canonical paths while allowing the immutable
// system /var alias to shorten Unix socket names on macOS.
pub(super) fn socket_bind_paths(ctx: &Composition, paths: &HostPaths) -> Result<HostPaths, String> {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::MetadataExt;
        let alias = std::path::Path::new("/var");
        let metadata = std::fs::symlink_metadata(alias).map_err(|e| e.to_string())?;
        let parent = std::fs::metadata("/").map_err(|e| e.to_string())?;
        if metadata.file_type().is_symlink()
            && metadata.uid() == 0
            && parent.uid() == 0
            && parent.mode() & 0o022 == 0
            && let Ok(target) = alias.canonicalize()
            && let Ok(home) = ctx.home.canonicalize()
            && let Ok(suffix) = home.strip_prefix(&target)
        {
            let relative = paths
                .app_root
                .strip_prefix(&ctx.home.canonicalize().map_err(|e| e.to_string())?)
                .map_err(|_| "application root is outside home".to_owned())?;
            return Ok(HostPaths {
                app_root: alias.join(suffix).join(relative),
            });
        }
    }
    let _ = ctx;
    Ok(paths.clone())
}

pub(super) fn ensure_layout(paths: &HostPaths) -> Result<(), String> {
    for dir in [
        paths.app_root.clone(),
        paths.app_root.join("operator"),
        paths.app_root.join("plugin"),
        paths.logs_dir(),
        paths.app_root.join("profiles"),
        paths.app_root.join("containers"),
        paths.app_root.join("workflows"),
        paths.app_root.join("workflows/editable"),
    ] {
        noko_fsafe::ensure_private_dir(&dir, &Default::default()).map_err(|e| e.to_string())?;
    }
    Ok(())
}

async fn build_application(
    ctx: &Composition,
    options: &ServeOptions,
    registry: &PluginInvocationRegistry,
    cancel: CancellationToken,
    resume_tx: tokio::sync::mpsc::UnboundedSender<String>,
    handoff: Arc<control::HandoffService>,
    probe_token: Option<String>,
) -> Result<
    (
        Arc<HttpApplication>,
        Arc<noko_store_sqlite::SqliteStore>,
        Arc<monitor_resume::ResumeNotifier>,
    ),
    String,
> {
    super::application::build(
        ctx,
        options,
        registry,
        cancel,
        resume_tx,
        handoff,
        probe_token,
    )
    .await
}

impl ServeLifecycle {
    async fn serve(
        &mut self,
        ctx: &Composition,
        original_ctx: &Composition,
        mut options: ServeOptions,
        paths: HostPaths,
        registry: PluginInvocationRegistry,
        transport: ServeTransport,
    ) -> Result<(), String> {
        let ServeTransport {
            probe_token,
            application,
            listener,
            monitor_store,
            resume_rx,
            monitor_notifier,
        } = transport;
        let bound = listener.local_addr().map_err(|e| e.to_string())?;
        let bind_paths = socket_bind_paths(original_ctx, &paths)?;
        let private = sockets::bind(&paths, &bind_paths, &options.profile)?;
        crate::composition::instances::profile::activate(&paths.app_root, &options.profile)?;
        let url = format!("http://{bound}");
        if let Some((config, _)) = &options.events {
            events::preflight_egress(config, &ctx.home, &ctx.cwd)?;
        }
        let event_host = events::event_plugin_host(ctx, &paths, &registry, true, url.parse().ok());
        if let Some(slot) = &options.event_serve_plugins {
            slot.set(
                crate::composition::execution::host_overrides::ServePlugins {
                    registry: registry.clone(),
                    api_url: url.parse().ok(),
                },
            )
            .map_err(|_| "event plugin authority already initialized")?;
        }
        let tcp = Arc::new(Mutex::new(Some(listener)));
        let plugin = Arc::new(Mutex::new(Some(private.plugin)));
        let control_listener = Arc::new(Mutex::new(Some(private.control)));
        let state = Arc::new(control::ServeState {
            monitor_store: monitor_store.clone(),
            monitor_notifier: Some(monitor_notifier.clone()),
            app_root: ctx.app_root.clone(),
            project_root: options
                .working_dir
                .clone()
                .unwrap_or_else(|| ctx.cwd.clone()),
            execution: Arc::new(
                crate::composition::execution_factory::RequestExecutionFactory {
                    registry: registry.clone(),
                    api_url: url.parse().ok(),
                },
            ),
            cancel: self.cancel.clone(),
            profile_root: (options.profile != "default").then(|| {
                crate::composition::instances::profile::root(&ctx.app_root, &options.profile)
            }),
        });
        let app = application.clone();
        let cancel = self.cancel.clone();
        self.supervisor.spawn(
            "http",
            RestartPolicy::Never,
            Arc::new(move || {
                let listener = tcp.lock().ok().and_then(|mut slot| slot.take());
                let app = app.clone();
                let cancel = cancel.clone();
                Box::pin(async move {
                    noko_server::serve(
                        listener.ok_or("listener already taken")?,
                        app,
                        ConnectionLimits::default(),
                        cancel,
                    )
                    .await
                    .map_err(|e| e.to_string())
                })
            }),
        );
        let cancel = self.cancel.clone();
        self.supervisor.spawn(
            "plugin-api",
            RestartPolicy::Never,
            Arc::new(move || {
                let listener = plugin.lock().ok().and_then(|mut slot| slot.take());
                let app = application.clone();
                let cancel = cancel.clone();
                Box::pin(async move {
                    noko_server::serve_unix(
                        listener.ok_or("listener already taken")?,
                        app,
                        ConnectionLimits::default(),
                        cancel,
                    )
                    .await
                    .map_err(|e| e.to_string())
                })
            }),
        );
        let cancel = self.cancel.clone();
        let token = private.token;
        let handoff = self.handoff.clone();
        let executable = ctx.executable.clone();
        self.supervisor.spawn(
            "control",
            RestartPolicy::Never,
            Arc::new(move || {
                let listener = control_listener
                    .lock()
                    .ok()
                    .and_then(|mut slot| slot.take());
                let state = state.clone();
                let token = token.clone();
                let cancel = cancel.clone();
                let handoff = handoff.clone();
                let executable = executable.clone();
                Box::pin(async move {
                    control::serve(
                        listener.ok_or("listener already taken")?,
                        token,
                        state,
                        cancel,
                        handoff,
                        executable,
                    )
                    .await
                })
            }),
        );
        if let Some(ready) = options.ready.take() {
            let _ = ready.send(());
        }
        let state_root = noko_fsafe::Root::open(&ctx.home.join(".noko"), true, None)
            .map_err(|e| e.to_string())?;
        let state_bytes = web_state_bytes(serde_json::json!({
            "host": bound.ip().to_string(),
            "port": bound.port(),
            "pid": std::process::id(),
            "probe_token": probe_token.as_deref(),
        }))
        .map_err(|e| e.to_string())?;
        {
            let _lock = lock_web_state(&state_root)?;
            state_root
                .write_atomic("serve-web.json", &state_bytes, 0o600)
                .map_err(|e| e.to_string())?;
        }
        println!("{url}");
        let mut monitor_ctx = normalize_context(ctx)?;
        if let Some(working_dir) = &options.working_dir {
            monitor_ctx.cwd = if working_dir.is_absolute() {
                working_dir.clone()
            } else {
                ctx.cwd.join(working_dir)
            };
        }
        let monitor_task = tokio::spawn(monitor_discovery::run(
            monitor_ctx,
            monitor_store,
            self.cancel.clone(),
            resume_rx,
            monitor_notifier,
            options.monitor_timings,
        ));
        let result = if let Some((config, dispatcher)) = options.events {
            events::run_events(
                config,
                dispatcher,
                &mut self.supervisor,
                self.cancel.clone(),
                event_host,
                options.event_runtime_environment,
                options.event_runtime_stdin,
                &ctx.home,
                &ctx.cwd,
            )
            .await
            .map_err(|e| e.to_string())
        } else {
            self.cancel.cancelled().await;
            Ok(())
        };
        self.cancel.cancel();
        let monitor_result = monitor_task
            .await
            .unwrap_or_else(|error| Err(error.to_string()));
        self.supervisor.shutdown(Duration::from_secs(5)).await;
        remove_own_web_state(&state_root, &state_bytes)?;
        result.and(monitor_result)
    }
}

fn lock_web_state(root: &noko_fsafe::Root) -> Result<noko_flock::LockFile, String> {
    let (file, info) = root
        .open_lock_file("serve-web.lock", 0o600)
        .map_err(|error| error.to_string())?;
    noko_fsafe::check_owner_policy(
        &info,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
        noko_fsafe::current_euid(),
    )
    .map_err(|error| error.to_string())?;
    let lock = noko_flock::LockFile::from_file(file);
    lock.lock(noko_flock::LockMode::Exclusive)
        .map_err(|error| error.to_string())?;
    Ok(lock)
}

fn web_state_bytes(mut value: serde_json::Value) -> Result<Vec<u8>, serde_json::Error> {
    value.sort_all_objects();
    serde_json::to_vec(&value)
}

fn remove_own_web_state(root: &noko_fsafe::Root, expected: &[u8]) -> Result<(), String> {
    let _lock = lock_web_state(root)?;
    match root.read_file("serve-web.json", 16 * 1024) {
        Ok(contents) if contents == expected => root
            .remove_file("serve-web.json")
            .map_err(|error| error.to_string()),
        _ => Ok(()),
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn web_state_bytes_sort_nested_objects() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            web_state_bytes(value).unwrap(),
            br#"{"a":0,"z":{"a":2,"z":1}}"#
        );
    }

    fn context(home: std::path::PathBuf) -> Composition {
        Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            cwd: home.clone(),
            app_root: home.join(".noko/nokoapp"),
            executable: std::env::current_exe().unwrap(),
            home,
        }
    }

    #[test]
    fn resolves_home_alias_but_rejects_private_directory_symlink() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let home = base.join("home");
        std::fs::create_dir(&home).unwrap();
        let alias = base.join("alias");
        symlink(&home, &alias).unwrap();
        let ctx = context(alias);
        let normalized = normalize_context(&ctx).unwrap();
        let paths = HostPaths {
            app_root: normalized.app_root,
        };
        ensure_layout(&paths).unwrap();

        let other = base.join("other");
        std::fs::create_dir(&other).unwrap();
        std::fs::remove_dir_all(home.join(".noko")).unwrap();
        symlink(other, home.join(".noko")).unwrap();
        assert!(ensure_layout(&paths).unwrap_err().contains("symbolic link"));
    }
    #[test]
    fn web_state_cleanup_preserves_replacement() {
        let home = tempfile::tempdir().unwrap();
        let root =
            noko_fsafe::Root::open(&home.path().canonicalize().unwrap(), true, None).unwrap();
        root.write_atomic("serve-web.json", b"server one", 0o600)
            .unwrap();
        remove_own_web_state(&root, b"server two").unwrap();
        assert_eq!(
            root.read_file("serve-web.json", 100).unwrap(),
            b"server one"
        );
        remove_own_web_state(&root, b"server one").unwrap();
        assert!(!home.path().join("serve-web.json").exists());
    }

    #[tokio::test]
    async fn default_temporary_home_can_bind_private_sockets() {
        let home = test_short_socket::home();
        let original = context(home.path().to_owned());
        let normalized = normalize_context(&original).unwrap();
        let paths = HostPaths {
            app_root: normalized.app_root,
        };
        ensure_layout(&paths).unwrap();
        let bind_paths = socket_bind_paths(&original, &paths).unwrap();
        let _sockets = sockets::bind(&paths, &bind_paths, "default").unwrap();
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        for socket in [
            bind_paths.control_socket_path().unwrap(),
            bind_paths.plugin_socket_path().unwrap(),
        ] {
            let parent = std::fs::metadata(socket.parent().unwrap()).unwrap();
            assert_eq!(parent.uid(), noko_fsafe::current_euid());
            assert_eq!(parent.permissions().mode() & 0o777, 0o700);
            assert_eq!(
                std::fs::metadata(socket).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }
}

#[cfg(test)]
mod test_short_socket {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/support/short_socket.rs"
    ));
}
