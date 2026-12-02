//! Event server composition and plugin ingress sharing.
use std::{collections::BTreeMap, path::Path, sync::Arc};

use noko_app_core::{paths::HostPaths, supervisor::Supervisor};
use noko_events::{EventDispatcher, EventError, serve::EventServer, validate::ValidatedConfig};
use noko_plugin::{
    invocation::PluginInvocationRegistry,
    launcher::{EventPluginHost, PluginLaunchHost},
    registry::PluginStore,
};
use tokio_util::sync::CancellationToken;
use url::Url;

/// `plugin_socket_bound` is true only after this process binds the plugin socket
/// with a PluginIngress that authenticates against a clone of `registry`.
pub(crate) fn event_plugin_host(
    ctx: &super::Composition,
    paths: &HostPaths,
    registry: &PluginInvocationRegistry,
    plugin_socket_bound: bool,
    api_url: Option<Url>,
) -> Option<Arc<EventPluginHost>> {
    if !plugin_socket_bound {
        return None;
    }
    let build = || -> Result<EventPluginHost, String> {
        build_event_plugin_host(
            paths,
            registry,
            api_url,
            &ctx.home,
            &ctx.cwd,
            &ctx.executable,
        )
    };
    match build() {
        Ok(host) => Some(Arc::new(host)),
        Err(cause) => {
            eprintln!("plugin host unavailable; webhooky sources disabled: {cause}");
            None
        }
    }
}

fn build_event_plugin_host(
    paths: &HostPaths,
    registry: &PluginInvocationRegistry,
    api_url: Option<Url>,
    owner_home: &Path,
    project: &Path,
    executable: &Path,
) -> Result<EventPluginHost, String> {
    let roots = [
        owner_home.join(".noko/plugins"),
        project.join(".noko/plugins"),
    ];
    let stores = roots
        .iter()
        .filter(|root| crate::commands::plugin::store_exists(root))
        .map(|root| PluginStore::open(root))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    let admission = super::execution::host::plugin_admission().map_err(|error| error.message)?;
    let worker_executable = executable
        .canonicalize()
        .map_err(|error| error.to_string())?;
    Ok(EventPluginHost::new(
        registry.clone(),
        stores,
        admission,
        PluginLaunchHost {
            app_root: paths.app_root.clone(),
            owner_home: owner_home.to_path_buf(),
            worker_executable,
            api_url,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        },
    ))
}

pub(crate) async fn run_events(
    config: ValidatedConfig,
    dispatcher: Arc<dyn EventDispatcher>,
    supervisor: &mut Supervisor,
    cancel: CancellationToken,
    host: Option<Arc<EventPluginHost>>,
    baseline: BTreeMap<String, String>,
    stdin: bool,
) -> Result<(), EventError> {
    let root = config
        .0
        .event_root
        .clone()
        .filter(|path| path.is_absolute())
        .ok_or_else(|| EventError::Invalid("absolute event root is required".into()))?;
    let receipts = if config.0.read_only {
        None
    } else {
        Some(Arc::new(noko_events::receipts::ReceiptLog::open(
            &root,
            "receipts.jsonl",
        )?))
    };
    let deps = noko_events::sources::registry::SourceDeps {
        event_root: root,
        receipts,
        read_only: config.0.read_only,
        event_plugins: host,
    };
    if stdin && baseline.is_empty() {
        return EventServer::run_with_reader(
            config,
            dispatcher,
            supervisor,
            cancel,
            deps,
            tokio::io::stdin(),
        )
        .await;
    }
    let (sender, receiver) = tokio::sync::mpsc::channel(4);
    let server = EventServer::run_with_baseline_environment(
        config,
        dispatcher,
        supervisor,
        cancel.clone(),
        deps,
        receiver,
        baseline,
    );
    if stdin {
        let forward =
            noko_events::runtime_env::forward_frames(tokio::io::stdin(), sender, cancel.clone());
        tokio::pin!(server, forward);
        tokio::select! {
            result = &mut server => result,
            result = &mut forward => match result {
                Ok(()) => server.await,
                Err(_) => { cancel.cancel(); let _ = server.await; Err(EventError::Invalid("invalid runtime environment channel".into())) }
            }
        }
    } else {
        server.await
    }
}

#[cfg(all(test, unix))]
mod composition_events_tests {
    use super::*;
    use noko_plugin::{
        auth::HttpBearerDispatch,
        invocation::{InvocationEntry, InvocationRegistration, ManifestEntry, ScopeSet},
        manifest::PluginManifest,
    };
    use std::{
        os::unix::net::UnixListener,
        time::{Duration, Instant},
    };

    fn test_context(home: &Path) -> super::super::Composition {
        super::super::Composition {
            env: Default::default(),
            home: home.to_owned(),
            cwd: home.to_owned(),
            app_root: home.join("app"),
            executable: std::env::current_exe().unwrap(),
        }
    }

    #[test]
    fn unbound_socket_disables_host() {
        let root = tempfile::tempdir().unwrap();
        let paths = HostPaths {
            app_root: root.path().canonicalize().unwrap().join("app"),
        };
        let ctx = test_context(root.path());
        assert!(
            event_plugin_host(&ctx, &paths, &PluginInvocationRegistry::new(), false, None)
                .is_none()
        );
    }

    #[test]
    fn bound_socket_shares_invocation_registry() {
        let root = tempfile::tempdir().unwrap();
        let paths = HostPaths {
            app_root: root.path().canonicalize().unwrap().join("app"),
        };
        paths.ensure_layout().unwrap();
        let _listener = UnixListener::bind(paths.plugin_socket_path().unwrap()).unwrap();
        let registry = PluginInvocationRegistry::new();
        let host = build_event_plugin_host(
            &paths,
            &registry,
            None,
            root.path(),
            root.path(),
            &std::env::current_exe().unwrap(),
        )
        .unwrap();
        let manifest = PluginManifest::parse(
            r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[events]]
name = "finish"
on = ["session.completed"]
executable = "bin/hook"
host_scopes = ["kv:write"]
"#,
        )
        .unwrap();
        let now = Instant::now();
        let lease = host
            .registry()
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Event("finish"))
                        .unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ScopeSet::default(),
                    confinement_established: true,
                    expires_at: now + Duration::from_secs(30),
                },
                now,
            )
            .unwrap();
        assert!(matches!(
            registry.dispatch_http_bearer(Some(lease.token().expose_secret()), now),
            HttpBearerDispatch::Plugin(_)
        ));
        let reverse = registry
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Event("finish"))
                        .unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ScopeSet::default(),
                    confinement_established: true,
                    expires_at: now + Duration::from_secs(30),
                },
                now,
            )
            .unwrap();
        assert!(matches!(
            host.registry()
                .dispatch_http_bearer(Some(reverse.token().expose_secret()), now),
            HttpBearerDispatch::Plugin(_)
        ));
    }
    #[test]
    fn plugin_host_unavailable_reports_cause() {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().join("project");
        let plugin = project.join(".noko/plugins");
        std::fs::create_dir_all(&plugin).unwrap();
        std::fs::create_dir(plugin.join("registry.json")).unwrap();
        let paths = HostPaths {
            app_root: root.path().join("app"),
        };
        let error = match build_event_plugin_host(
            &paths,
            &PluginInvocationRegistry::new(),
            None,
            root.path(),
            &project,
            &std::env::current_exe().unwrap(),
        ) {
            Ok(_) => panic!("invalid registry must fail"),
            Err(error) => error,
        };
        assert!(!error.is_empty());
    }
}
