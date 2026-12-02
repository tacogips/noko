//! Supervision of the server transports and optional event sources.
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
}

pub(super) async fn run(
    ctx: &Composition,
    mut options: ServeOptions,
    cancel: CancellationToken,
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
    let registry = PluginInvocationRegistry::new();
    let application = build_application(ctx, &options, &registry, cancel.clone()).await?;
    let supervisor = Supervisor::new(paths.logs_dir(), noko_redact::Redactor::new())
        .map_err(|e| e.to_string())?;
    let mut lifecycle = ServeLifecycle { supervisor, cancel };
    lifecycle
        .serve(
            ctx,
            original_ctx,
            options,
            paths,
            registry,
            (application, listener),
        )
        .await
}

fn normalize_context(ctx: &Composition) -> Result<Composition, String> {
    // HOME may contain a platform-owned alias such as macOS /var. Resolve the
    // existing home before creating private descendants; never resolve the new
    // socket or application directories through a symlink.
    let home = ctx.home.canonicalize().map_err(|e| e.to_string())?;
    let relative_root = ctx
        .app_root
        .strip_prefix(&ctx.home)
        .map_err(|_| "application root is outside home".to_owned())?;
    Ok(Composition {
        env: ctx.env.clone(),
        home: home.clone(),
        cwd: ctx.cwd.clone(),
        app_root: home.join(relative_root),
        executable: ctx.executable.clone(),
    })
}

// Keep directory validation on canonical paths while allowing the immutable
// system /var alias to shorten Unix socket names on macOS.
fn socket_bind_paths(ctx: &Composition, paths: &HostPaths) -> Result<HostPaths, String> {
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
            && let Ok(suffix) = ctx.home.strip_prefix(alias)
            && let Ok(target) = alias.canonicalize()
            && target.join(suffix) == ctx.home.canonicalize().map_err(|e| e.to_string())?
        {
            let relative = paths
                .app_root
                .strip_prefix(&ctx.home.canonicalize().map_err(|e| e.to_string())?)
                .map_err(|_| "application root is outside home".to_owned())?;
            return Ok(HostPaths {
                app_root: ctx.home.join(relative),
            });
        }
    }
    let _ = ctx;
    Ok(paths.clone())
}

fn ensure_layout(paths: &HostPaths) -> Result<(), String> {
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
) -> Result<Arc<HttpApplication>, String> {
    super::application::build(ctx, options, registry, cancel).await
}

impl ServeLifecycle {
    async fn serve(
        &mut self,
        ctx: &Composition,
        original_ctx: &Composition,
        options: ServeOptions,
        paths: HostPaths,
        registry: PluginInvocationRegistry,
        transport: (Arc<HttpApplication>, tokio::net::TcpListener),
    ) -> Result<(), String> {
        let (application, listener) = transport;
        let bound = listener.local_addr().map_err(|e| e.to_string())?;
        let bind_paths = socket_bind_paths(original_ctx, &paths)?;
        let private = sockets::bind(&paths, &bind_paths)?;
        let url = format!("http://{bound}");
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
            execution: Arc::new(
                crate::composition::execution_factory::RequestExecutionFactory {
                    registry: registry.clone(),
                    api_url: url.parse().ok(),
                },
            ),
            cancel: self.cancel.clone(),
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
                Box::pin(async move {
                    control::serve(
                        listener.ok_or("listener already taken")?,
                        token,
                        state,
                        cancel,
                    )
                    .await
                })
            }),
        );
        let state_root = noko_fsafe::Root::open(&ctx.home.join(".noko"), true, None)
            .map_err(|e| e.to_string())?;
        let state_bytes = serde_json::to_vec(&serde_json::json!({
            "host": bound.ip().to_string(),
            "port": bound.port(),
            "pid": std::process::id(),
        }))
        .map_err(|e| e.to_string())?;
        {
            let _lock = lock_web_state(&state_root)?;
            state_root
                .write_atomic("serve-web.json", &state_bytes, 0o600)
                .map_err(|e| e.to_string())?;
        }
        println!("{url}");
        let result = if let Some((config, dispatcher)) = options.events {
            events::run_events(
                config,
                dispatcher,
                &mut self.supervisor,
                self.cancel.clone(),
                event_host,
                options.event_runtime_environment,
                options.event_runtime_stdin,
            )
            .await
            .map_err(|e| e.to_string())
        } else {
            self.cancel.cancelled().await;
            Ok(())
        };
        self.cancel.cancel();
        self.supervisor.shutdown(Duration::from_secs(5)).await;
        remove_own_web_state(&state_root, &state_bytes)?;
        result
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

    fn context(home: std::path::PathBuf) -> Composition {
        Composition {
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
        let home = tempfile::tempdir().unwrap();
        let original = context(home.path().to_owned());
        let normalized = normalize_context(&original).unwrap();
        let paths = HostPaths {
            app_root: normalized.app_root,
        };
        ensure_layout(&paths).unwrap();
        let bind_paths = socket_bind_paths(&original, &paths).unwrap();
        let _sockets = sockets::bind(&paths, &bind_paths).unwrap();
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
