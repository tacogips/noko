//! Event server composition and plugin ingress sharing.
use std::{collections::BTreeMap, path::Path, sync::Arc};

use noko_app_core::{paths::HostPaths, supervisor::Supervisor};
use noko_events::{
    EventDispatcher, EventError, EventSourceSpec, serve::EventServer, validate::ValidatedConfig,
};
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
    let admission =
        super::execution::host::plugin_admission(owner_home).map_err(|error| error.message)?;
    let worker_executable = executable
        .canonicalize()
        .map_err(|error| error.to_string())?;
    let policy_root = paths.app_root.clone();
    let policy_stores = stores
        .iter()
        .map(|store| PluginStore::open(store.path()))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    let authorize = std::sync::Arc::new(
        move |id: &noko_plugin::manifest::PluginId, path: &std::path::Path, scopes: &[String]| {
            let stores: Vec<_> = policy_stores.iter().collect();
            let tier = noko_adapter::workflow_plugin::pinned_policy::required_tier(scopes, false)
                .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)?;
            let policy = noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchPolicy::new(
                &policy_root,
                &stores,
                id,
                path,
                tier,
            )
            .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)?;
            policy
                .authorize(path)
                .map(|permit| Box::new(permit) as Box<dyn Send>)
                .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)
        },
    );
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
        authorize,
    ))
}

// This preflight rejects unapproved egress before the event server starts. The
// launcher must also recheck at each spawn to close the remaining race.
pub(crate) fn preflight_egress(
    config: &ValidatedConfig,
    home: &Path,
    project: &Path,
) -> Result<(), String> {
    use noko_plugin::{
        approval::{self, ApprovalKind},
        manifest::PluginId,
        registry::PluginSource,
    };
    for source in &config.0.sources {
        let EventSourceSpec::Webhooky {
            plugin, network, ..
        } = source
        else {
            continue;
        };
        if !network.unwrap_or(true) {
            continue;
        }
        let name = plugin.as_deref().unwrap_or("webhooky");
        let missing =
            || format!("event plugin {name} requires egress approval for its verified release");
        let id = PluginId::parse(name).map_err(|_| missing())?;
        let root = home.join(".noko/plugins");
        if !crate::commands::plugin::store_exists(&root) {
            return Err(missing());
        }
        let lock = noko_flock::LockFile::open(&root.join(".release-transaction.lock"))
            .map_err(|_| missing())?;
        lock.lock(noko_flock::LockMode::Exclusive)
            .map_err(|_| missing())?;
        let store = PluginStore::open(&root).map_err(|_| missing())?;
        let snapshot = store.read().map_err(|_| missing())?;
        let record = snapshot
            .get(&id)
            .filter(|record| record.enabled() && record.source_kind() == PluginSource::Installed)
            .ok_or_else(missing)?;
        let project_root = project.join(".noko/plugins");
        if project_root != root && crate::commands::plugin::store_exists(&project_root) {
            let local = PluginStore::open(&project_root).map_err(|_| missing())?;
            if local
                .read()
                .map_err(|_| missing())?
                .get(&id)
                .is_some_and(|record| record.enabled())
            {
                return Err(missing());
            }
        }
        let verified = approval::read_verified_installation(
            &root
                .join("verified-releases")
                .join(format!("{}.json", id.as_str())),
        )
        .map_err(|_| missing())?;
        if verified.record != *record
            || verified.release_id.plugin != name
            || verified.signature_sha256.len() != 64
            || !verified
                .signature_sha256
                .bytes()
                .all(|b| b.is_ascii_hexdigit())
        {
            return Err(missing());
        }
        let digest = approval::installed_dir_digest(record.root_path()).map_err(|_| missing())?;
        if digest != verified.installed_dir_digest
            || store.read().map_err(|_| missing())?.get(&id) != Some(record)
        {
            return Err(format!(
                "installed release changed since verification: {name}"
            ));
        }
        let receipts = approval::read_receipts(
            &home.join(".config/noko/config.toml"),
            &ApprovalKind::Egress,
        )
        .map_err(|_| missing())?;
        if !receipts.iter().any(|receipt| {
            receipt.matches_installation(Some(&verified.release_id), &digest, &ApprovalKind::Egress)
        }) {
            return Err(format!(
                "event plugin {}@{}+sha256:{} requires egress approval",
                verified.release_id.plugin,
                verified.release_id.version,
                verified.release_id.artifact_sha256
            ));
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn run_events(
    config: ValidatedConfig,
    dispatcher: Arc<dyn EventDispatcher>,
    supervisor: &mut Supervisor,
    cancel: CancellationToken,
    host: Option<Arc<EventPluginHost>>,
    baseline: BTreeMap<String, String>,
    stdin: bool,
    home: &Path,
    project: &Path,
) -> Result<(), EventError> {
    preflight_egress(&config, home, project).map_err(EventError::Invalid)?;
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
        super::super::Composition::from_parts(
            Default::default(),
            Default::default(),
            home.to_owned(),
            home.to_owned(),
            home.join("app"),
            std::env::current_exe().unwrap(),
        )
    }

    #[test]
    fn egress_preflight_requires_current_unrevoked_receipt() {
        use noko_plugin::{
            approval::{self, ApprovalKind, ApprovalReceipt, ReleaseId, VerifiedInstallation},
            manifest::PluginId,
            registry::{ManifestDigest, PluginRecord},
        };
        let temp = tempfile::tempdir().unwrap();
        let home_path = temp.path().canonicalize().unwrap();
        let home = home_path.as_path();
        let project = home.join("project");
        let root = home.join(".noko/plugins");
        let store = PluginStore::create(&root).unwrap();
        let id = PluginId::parse("webhooky").unwrap();
        let record = PluginRecord::installed(
            id,
            &root,
            Url::parse("https://example.invalid/plugin").unwrap(),
            chrono::Utc::now(),
            ManifestDigest::of(b"manifest"),
        )
        .unwrap();
        std::fs::create_dir_all(record.root_path()).unwrap();
        let content = record.root_path().join("content");
        std::fs::write(&content, b"original").unwrap();
        store
            .update(|snapshot| snapshot.insert(record.clone()))
            .unwrap();
        let digest = approval::installed_dir_digest(record.root_path()).unwrap();
        let release = ReleaseId {
            registry: "example".into(),
            plugin: "webhooky".into(),
            version: "1.0.0".into(),
            target: "test".into(),
            artifact_sha256: "a".repeat(64),
        };
        let verified = VerifiedInstallation {
            release_id: release.clone(),
            signature_sha256: "b".repeat(64),
            installed_dir_digest: digest.clone(),
            record,
        };
        approval::write_verified_installation(
            &root.join("verified-releases/webhooky.json"),
            &verified,
        )
        .unwrap();
        let config = ValidatedConfig(serde_json::from_value(serde_json::json!({"sources": [{"kind":"webhooky", "id":"source", "fetch_uuid":"fixture"}], "rules": []})).unwrap());
        assert!(
            preflight_egress(&config, home, &project)
                .unwrap_err()
                .contains("requires egress approval")
        );
        noko_fsafe::ensure_private_dir(&home.join(".config/noko"), &Default::default()).unwrap();
        let path = home.join(".config/noko/config.toml");
        let receipt = ApprovalReceipt {
            release_id: release,
            installed_dir_digest: digest,
            approved_at: chrono::Utc::now(),
            kind: ApprovalKind::Egress,
            egress_hosts: vec!["example.invalid".into()],
        };
        let key = format!("webhooky@1.0.0+sha256:{}", "a".repeat(64));
        approval::write_receipt(&path, &ApprovalKind::Egress, &key, Some(receipt.clone())).unwrap();
        assert!(preflight_egress(&config, home, &project).is_ok());
        approval::write_receipt(&path, &ApprovalKind::Egress, &key, None).unwrap();
        assert!(
            preflight_egress(&config, home, &project)
                .unwrap_err()
                .contains("requires egress approval")
        );
        approval::write_receipt(&path, &ApprovalKind::Egress, &key, Some(receipt)).unwrap();
        std::fs::write(content, b"changed").unwrap();
        assert!(
            preflight_egress(&config, home, &project)
                .unwrap_err()
                .contains("installed release changed")
        );
        let disabled = ValidatedConfig(serde_json::from_value(serde_json::json!({"sources": [{"kind":"webhooky", "id":"source", "fetch_uuid":"fixture", "network":false}], "rules": []})).unwrap());
        assert!(preflight_egress(&disabled, home, &project).is_ok());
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
        let root = test_short_socket::home();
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

#[cfg(test)]
mod test_short_socket {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/support/short_socket.rs"
    ));
}
