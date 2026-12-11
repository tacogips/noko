//! Listener for plugin invocations in a standalone workflow run.
use super::{application, lifecycle};
use crate::composition::Composition;
use noko_app_core::paths::HostPaths;
use noko_plugin::invocation::PluginInvocationRegistry;
use std::{os::unix::fs::MetadataExt, path::PathBuf, sync::Arc};
use tokio::{net::TcpListener, task::JoinHandle};
use tokio_util::sync::CancellationToken;

pub(crate) struct PluginListener {
    cancel: CancellationToken,
    tasks: Vec<JoinHandle<()>>,
    socket: PathBuf,
    inode: u64,
    working: PathBuf,
    pub registry: PluginInvocationRegistry,
    pub api_url: url::Url,
}

impl PluginListener {
    pub(crate) async fn start(
        ctx: &Composition,
        working: &std::path::Path,
        _session_store: Option<&std::path::Path>,
    ) -> Result<Self, String> {
        let normalized = lifecycle::normalize_context(ctx)?;
        let paths = HostPaths {
            app_root: normalized.app_root.clone(),
        };
        lifecycle::ensure_layout(&paths)?;
        let bind_paths = lifecycle::socket_bind_paths(ctx, &paths)?;
        let socket = bind_paths.plugin_socket_path().map_err(|e| e.to_string())?;
        let plugin = noko_server::bind_private_unix(&socket).map_err(|e| {
            if e.kind() == std::io::ErrorKind::AddrInUse {
                "plugin socket in use: stop the running noko serve or run the workflow through --endpoint".to_owned()
            } else {
                e.to_string()
            }
        })?;
        let inode = std::fs::symlink_metadata(&socket)
            .map_err(|e| e.to_string())?
            .ino();
        let tcp = match TcpListener::bind("127.0.0.1:0").await {
            Ok(tcp) => tcp,
            Err(error) => {
                let _ = std::fs::remove_file(&socket);
                return Err(error.to_string());
            }
        };
        let bound = tcp.local_addr().map_err(|e| e.to_string())?;
        let cancel = CancellationToken::new();
        let registry = PluginInvocationRegistry::new();
        let api_url: url::Url = format!("http://{bound}")
            .parse()
            .map_err(|e: url::ParseError| e.to_string())?;
        let app = match build_plugin_application(&normalized, working, &registry, &api_url) {
            Ok(app) => Arc::new(app),
            Err(error) => {
                let _ = std::fs::remove_file(&socket);
                return Err(error);
            }
        };
        let plugin_cancel = cancel.clone();
        let plugin_app = app.clone();
        let plugin_task = tokio::spawn(async move {
            let _ = noko_server::serve_unix(plugin, plugin_app, Default::default(), plugin_cancel)
                .await;
        });
        let tcp_cancel = cancel.clone();
        let tcp_task = tokio::spawn(async move {
            let _ = noko_server::serve(tcp, app, Default::default(), tcp_cancel).await;
        });
        Ok(Self {
            cancel,
            tasks: vec![plugin_task, tcp_task],
            socket,
            inode,
            working: working.to_owned(),
            registry,
            api_url,
        })
    }

    /// Reuse the fixed plugin socket across nested standalone executions.
    pub(crate) async fn shared(
        ctx: &Composition,
        working: &std::path::Path,
    ) -> Result<Arc<Self>, String> {
        static LISTENERS: std::sync::OnceLock<
            tokio::sync::Mutex<std::collections::HashMap<PathBuf, std::sync::Weak<PluginListener>>>,
        > = std::sync::OnceLock::new();
        let mut listeners = LISTENERS.get_or_init(Default::default).lock().await;
        if let Some(listener) = listeners
            .get(&ctx.app_root)
            .and_then(std::sync::Weak::upgrade)
        {
            if listener.working != working {
                return Err(
                    "plugin listener is already in use for a different working directory".into(),
                );
            }
            return Ok(listener);
        }
        let listener = Arc::new(Self::start(ctx, working, None).await?);
        listeners.insert(ctx.app_root.clone(), Arc::downgrade(&listener));
        Ok(listener)
    }
}

fn build_plugin_application(
    ctx: &Composition,
    working: &std::path::Path,
    registry: &PluginInvocationRegistry,
    api_url: &url::Url,
) -> Result<noko_server::HttpApplication, String> {
    let plugin_ctx = Composition {
        parity_overrides: ctx.parity_overrides.clone(),
        env: ctx.env.clone(),
        home: ctx.home.clone(),
        cwd: working.to_owned(),
        app_root: ctx.app_root.clone(),
        executable: ctx.executable.clone(),
    };
    let provider = crate::composition::graphql_bundle::plugin_provider(
        &plugin_ctx,
        registry.clone(),
        Some(api_url.clone()),
    )?;
    let schema = noko_graphql::GraphqlSchema::plugin_only(Arc::new(provider));
    let keys =
        Arc::new(noko_server::api_keys::ApiKeyStore::new(&ctx.home).map_err(|e| e.to_string())?);
    let principals = Arc::new(noko_server::HostPrincipalSources::new(
        registry.clone(),
        keys,
        ctx.clock(),
        std::time::Instant::now,
    ));
    let authority = api_url.authority();
    Ok(noko_server::HttpApplication::new(
        noko_server::ServerAdmission {
            origin: api_url.origin().ascii_serialization(),
            authority: authority.to_owned(),
            csrf_token: noko_server::mint_csrf_token()?,
            anonymous_scope: None,
        },
        Arc::new(schema),
        principals,
        application::new_identity("noko")?,
    )
    .plugin_only())
}

impl Drop for PluginListener {
    fn drop(&mut self) {
        self.cancel.cancel();
        for task in &self.tasks {
            task.abort();
        }
        if std::fs::symlink_metadata(&self.socket)
            .is_ok_and(|metadata| metadata.ino() == self.inode)
        {
            let _ = std::fs::remove_file(&self.socket);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn standalone_plugin_token_cannot_query_full_graphql_surface() {
        use noko_plugin::invocation::{
            InvocationEntry, InvocationRegistration, ManifestEntry, ScopeSet,
        };
        use noko_plugin::manifest::PluginManifest;
        use std::os::unix::fs::PermissionsExt;
        use std::time::{Duration, Instant};

        let root = test_short_socket::home();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let home = root.path().canonicalize().unwrap();
        let work = home.join("work");
        let plugin = home.join("fixture-plugin");
        std::fs::create_dir(&work).unwrap();
        std::fs::create_dir_all(plugin.join("bin")).unwrap();
        let manifest_text = "id='fixture'\nname='Fixture'\nversion='1.0.0'\nplatforms=['linux-x64','linux-arm64','darwin-x64','darwin-arm64']\n[[actions]]\nname='run'\nexecutable='bin/run'\nhost_scopes=['plugin:read']\n";
        std::fs::write(plugin.join("noko-plugin.toml"), manifest_text).unwrap();
        std::fs::write(plugin.join("bin/run"), "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(
            plugin.join("bin/run"),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        let store =
            noko_plugin::registry::PluginStore::create(&home.join(".noko/plugins")).unwrap();
        let admission = crate::composition::execution::host::plugin_admission(&home).unwrap();
        noko_plugin::lifecycle::PluginLifecycle::new(&store, &admission)
            .link(&plugin, "2025-01-02T03:04:05Z".parse().unwrap())
            .unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: home.clone(),
            cwd: work.clone(),
            app_root: home.join(".noko/nokoapp"),
            executable: std::env::current_exe().unwrap(),
        };
        let listener = PluginListener::start(&ctx, &work, None).await.unwrap();
        let manifest = PluginManifest::parse(manifest_text).unwrap();
        let now = Instant::now();
        let lease = listener
            .registry
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("run"))
                        .unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ScopeSet::new(["plugin:read"]).unwrap(),
                    confinement_established: true,
                    expires_at: now + Duration::from_secs(30),
                },
                now,
            )
            .unwrap();
        let address = ("127.0.0.1", listener.api_url.port().unwrap());
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        let body = r#"{"query":"{ plugin(id: \"fixture\") { id } }"}"#;
        let request = format!(
            "POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            address.1,
            lease.token().expose_secret(),
            body.len(),
            body
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut wire = String::new();
        stream.read_to_string(&mut wire).await.unwrap();
        assert!(wire.starts_with("HTTP/1.1 200"), "{wire}");
        assert!(wire.contains("\"id\":\"fixture\""), "{wire}");
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        let body = r#"{"query":"{ workflowInstances }"}"#;
        let request = format!(
            "POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            address.1,
            lease.token().expose_secret(),
            body.len(),
            body
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut wire = String::new();
        stream.read_to_string(&mut wire).await.unwrap();
        assert!(wire.starts_with("HTTP/1.1 403"), "{wire}");
        assert!(wire.contains("scope_insufficient"), "{wire}");
    }

    #[tokio::test]
    async fn standalone_listener_rejects_non_plugin_surface_and_credentials() {
        let root = test_short_socket::home();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let home = root.path().canonicalize().unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: home.clone(),
            cwd: home.clone(),
            app_root: home.join(".noko/nokoapp"),
            executable: std::env::current_exe().unwrap(),
        };
        let listener = PluginListener::start(&ctx, &home, None).await.unwrap();
        let address = ("127.0.0.1", listener.api_url.port().unwrap());
        for (method, path, extra) in [
            ("GET", "/healthz", ""),
            ("GET", "/api/v1/bootstrap", ""),
            ("GET", "/api/v1/auth/status", ""),
            ("POST", "/graphql", "Content-Type: application/json\r\n"),
            (
                "POST",
                "/graphql",
                "Authorization: Bearer invalid\r\nContent-Type: application/json\r\n",
            ),
        ] {
            let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
            let request = format!(
                "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\n{extra}Content-Length: 0\r\nConnection: close\r\n\r\n",
                address.1
            );
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut wire = String::new();
            stream.read_to_string(&mut wire).await.unwrap();
            assert!(!wire.starts_with("HTTP/1.1 200"), "{path}: {wire}");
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
