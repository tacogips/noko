//! Host-side validation and plugin lifecycle dispatch for TUI requests.
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::Duration,
};

use noko_app_core::{
    sandbox_policy::{PluginBinaryTier, PluginPolicyAuthority, SandboxPluginBinaryPolicy},
    tui_bridge::PluginRequest,
};
use noko_plugin::{
    invocation::PluginInvocationRegistry,
    launcher::{
        AuthorizedAction, PluginLaunchError, PluginLaunchHost, PluginLaunchOptions, PluginLauncher,
    },
    lifecycle::PluginLifecycle,
    manifest::PluginId,
    registry::PluginStore,
    resolution::{PluginResolver, ResolvedWorkflowAction},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

pub(super) struct PluginRuntime {
    pub registry: PluginInvocationRegistry,
    pub executable: PathBuf,
    pub cancel: CancellationToken,
}

pub(super) async fn dispatch(
    app_root: &Path,
    op: &str,
    args: &Value,
    env: &noko_sandbox::EnvMap,
    runtime: Option<&PluginRuntime>,
) -> Result<Value, String> {
    dispatch_with_worker(app_root, op, args, None, env, runtime).await
}

#[cfg(test)]
async fn dispatch_test(app_root: &Path, op: &str, args: &Value) -> Result<Value, String> {
    dispatch(app_root, op, args, &Default::default(), None).await
}

async fn dispatch_with_worker(
    app_root: &Path,
    op: &str,
    args: &Value,
    worker: Option<&Path>,
    env: &noko_sandbox::EnvMap,
    runtime: Option<&PluginRuntime>,
) -> Result<Value, String> {
    let authority = PluginPolicyAuthority::open(app_root, PluginBinaryTier::Admin)?;
    if op == "tui.set_sandbox_ceiling" {
        let requested: SandboxPluginBinaryPolicy =
            serde_json::from_value(args.clone()).map_err(|_| "invalid sandbox policy")?;
        let effective = authority.narrow(&requested)?;
        return Ok(json!({"accepted": true, "ceiling": effective}));
    }
    let request: PluginRequest =
        serde_json::from_value(args.clone()).map_err(|_| "invalid plugin request")?;
    let home = app_root
        .parent()
        .filter(|p| p.file_name().is_some_and(|n| n == ".noko"))
        .and_then(Path::parent)
        .ok_or("invalid host application root")?;
    let admission =
        crate::composition::execution::host::plugin_admission(home).map_err(|e| e.message)?;
    let store = PluginStore::create(&home.join(".noko/plugins")).map_err(|e| e.to_string())?;
    let lifecycle = PluginLifecycle::new(&store, &admission);
    match request {
        PluginRequest::Link { path } => {
            lifecycle
                .link(Path::new(&path), chrono::Utc::now())
                .map_err(|e| e.to_string())?;
        }
        PluginRequest::Enable { id } => {
            let id = PluginId::parse(&id).map_err(|e| e.to_string())?;
            lifecycle
                .enable(&id, chrono::Utc::now())
                .map_err(|e| e.to_string())?;
        }
        PluginRequest::Disable { id } => {
            let id = PluginId::parse(&id).map_err(|e| e.to_string())?;
            lifecycle
                .disable(&id, chrono::Utc::now())
                .map_err(|e| e.to_string())?;
        }
        PluginRequest::RunPinned { id, action } => {
            let (id, requested_version) =
                id.rsplit_once('@').ok_or("plugin version is required")?;
            let id = PluginId::parse(id).map_err(|e| e.to_string())?;
            let admitted = lifecycle.admit_enabled(&id).map_err(|e| e.to_string())?;
            if admitted.manifest().version().to_string() != requested_version {
                return Err("pinned plugin version is unavailable".into());
            }
            let manifest_action = admitted
                .manifest()
                .actions()
                .iter()
                .find(|entry| entry.name == action)
                .ok_or("plugin action unavailable")?;
            let workflow = manifest_action
                .workflow_ids
                .first()
                .ok_or("action has no workflow binding")?;
            let stores = [&store];
            let ResolvedWorkflowAction::External(resolved) =
                PluginResolver::new(&stores, &admission)
                    .resolve_manifest_action(workflow)
                    .map_err(|e| e.to_string())?
            else {
                return Err("plugin action unavailable".into());
            };
            if resolved.plugin_id() != &id || resolved.action_name() != action {
                return Err("plugin action binding mismatch".into());
            }
            let policy = crate::commands::plugin::launch_policy::PinnedLaunchPolicy::new(
                app_root,
                &stores,
                &id,
                resolved.pinned_executable(),
                crate::commands::plugin::launch_policy::required_tier(
                    resolved.declared_host_scopes(),
                    false,
                )?,
            )?;
            let authorize = |path: &Path| {
                policy
                    .authorize(path)
                    .map(|permit| Box::new(permit) as Box<dyn Send>)
                    .map_err(|_| PluginLaunchError::GrantDenied)
            };
            let host = PluginLaunchHost {
                app_root: app_root.to_owned(),
                owner_home: home.to_owned(),
                worker_executable: match worker {
                    Some(path) => path.to_owned(),
                    None => runtime
                        .ok_or("plugin runtime unavailable")?
                        .executable
                        .clone(),
                },
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            };
            let fallback_registry = PluginInvocationRegistry::new();
            let registry = runtime.map_or(&fallback_registry, |runtime| &runtime.registry);
            let launcher = PluginLauncher::new(registry, &stores, &admission, &host, &authorize);
            let version = resolved.version();
            let digest = resolved.manifest_digest();
            let authorized = AuthorizedAction {
                workflow,
                plugin: &id,
                action: &action,
                version: &version,
                manifest_digest: &digest,
                executable: resolved.pinned_executable(),
                resolved: &resolved,
            };
            let result = launcher
                .run_authorized_action(
                    &authorized,
                    PluginLaunchOptions::isolated(Duration::from_secs(120)),
                    runtime.map_or_else(CancellationToken::new, |runtime| runtime.cancel.clone()),
                )
                .await
                .map_err(|e| e.to_string())?;
            return Ok(json!({"accepted": true, "exit_code": result.exit_code}));
        }
        PluginRequest::Install { id } => {
            let source = Path::new(&id);
            if source.is_absolute() {
                lifecycle
                    .link(source, chrono::Utc::now())
                    .map_err(|e| e.to_string())?;
            } else {
                crate::commands::plugin::acquire::install_catalog_for_tui(home, app_root, &id, env)
                    .await?;
            }
        }
    }
    Ok(json!({"accepted": true}))
}

#[cfg(test)]
pub(in crate::composition::serve) mod tests {
    use super::dispatch_test as dispatch;
    use super::*;

    #[cfg(unix)]
    #[tokio::test]
    async fn run_pinned_rejects_record_tier_ceiling_and_changed_binary() {
        use noko_plugin::registry::PluginTrustTier;
        use std::os::unix::fs::PermissionsExt;
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap().join(".noko/app");
        let source = home.path().canonicalize().unwrap().join("source");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(source.join("bin")).unwrap();
        let platform = match (std::env::consts::OS, std::env::consts::ARCH) {
            ("macos", "aarch64") => "darwin-arm64",
            ("macos", "x86_64") => "darwin-x64",
            ("linux", "aarch64") => "linux-arm64",
            ("linux", "x86_64") => "linux-x64",
            _ => return,
        };
        let manifest = format!(
            r#"id = "fixture"
name = "Fixture"
version = "1.0.0"
min_noko_version = "0.0.0"
platforms = ["{platform}"]
[[actions]]
name = "write"
executable = "bin/writer"
workflow_ids = ["noko/fixture-write"]
host_scopes = ["kv:write"]
"#
        );
        std::fs::write(source.join("noko-plugin.toml"), manifest).unwrap();
        let binary = source.join("bin/writer");
        std::fs::write(&binary, b"#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        dispatch(&root, "tui.plugin", &json!({"Link": {"path": source}}))
            .await
            .unwrap();
        let run = json!({"RunPinned": {"id": "fixture@1.0.0", "action": "write"}});
        assert!(
            dispatch(&root, "tui.plugin", &run)
                .await
                .unwrap_err()
                .contains("trust tier")
        );
        let store =
            PluginStore::open(&home.path().canonicalize().unwrap().join(".noko/plugins")).unwrap();
        let id = PluginId::parse("fixture").unwrap();
        store
            .update(|snapshot| {
                let record = snapshot.get_mut(&id).unwrap();
                let digest = record.binary_digest(&binary).unwrap();
                record.set_binary_policy(
                    PluginTrustTier::Write,
                    BTreeMap::from([(binary.clone(), digest)]),
                );
                Ok(())
            })
            .unwrap();
        dispatch(
            &root,
            "tui.set_sandbox_ceiling",
            &json!({"allowed_executables": null, "denied_executables": [], "max_tier": "Read"}),
        )
        .await
        .unwrap();
        assert!(
            dispatch(&root, "tui.plugin", &run)
                .await
                .unwrap_err()
                .contains("ceiling")
        );
        std::fs::write(&binary, b"changed").unwrap();
        assert!(
            dispatch(&root, "tui.plugin", &run)
                .await
                .unwrap_err()
                .contains("digest changed")
        );
    }

    #[cfg(target_os = "macos")]
    pub(in crate::composition::serve) struct RuntimeFixture {
        pub home: tempfile::TempDir,
        pub root: PathBuf,
        pub run: Value,
        pub registry: PluginInvocationRegistry,
        pub worker: PathBuf,
        pub token_path: PathBuf,
        pub socket: std::os::unix::net::UnixListener,
    }

    #[cfg(target_os = "macos")]
    pub(in crate::composition::serve) async fn runtime_fixture() -> RuntimeFixture {
        use noko_plugin::registry::PluginTrustTier;
        use std::os::unix::{fs::PermissionsExt, net::UnixListener};
        let home = tempfile::Builder::new()
            .prefix("nk-IMPL11-")
            .tempdir_in("/private/tmp")
            .unwrap();
        let root = home.path().canonicalize().unwrap().join(".noko/app");
        let source = home.path().canonicalize().unwrap().join("source");
        std::fs::create_dir_all(root.join("plugin")).unwrap();
        let socket = UnixListener::bind(root.join("plugin/plugin-api.sock")).unwrap();
        std::fs::create_dir_all(source.join("bin")).unwrap();
        let platform = match std::env::consts::ARCH {
            "aarch64" => "darwin-arm64",
            "x86_64" => "darwin-x64",
            _ => panic!("unsupported architecture"),
        };
        let manifest = format!(
            r#"id = "fixture"
name = "Fixture"
version = "1.0.0"
min_noko_version = "0.0.0"
platforms = ["{platform}"]
[[actions]]
name = "write"
executable = "bin/writer"
workflow_ids = ["noko/fixture-write"]
host_scopes = ["kv:write"]
"#
        );
        std::fs::write(source.join("noko-plugin.toml"), manifest).unwrap();
        let binary = source.join("bin/writer");
        std::fs::write(&binary, b"#!/bin/sh\nprintf %s \"$NOKO_PLUGIN_AUTH_TOKEN\" > \"$NOKO_PLUGIN_STATE_DIR/token\"\nexec /bin/sleep 3600\n").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        dispatch(&root, "tui.plugin", &json!({"Link": {"path": source}}))
            .await
            .unwrap();
        let run = json!({"RunPinned": {"id": "fixture@1.0.0", "action": "write"}});
        assert!(
            dispatch(&root, "tui.plugin", &run)
                .await
                .unwrap_err()
                .contains("trust tier")
        );
        let store =
            PluginStore::open(&home.path().canonicalize().unwrap().join(".noko/plugins")).unwrap();
        let admission = crate::composition::execution::host::plugin_admission(
            &home.path().canonicalize().unwrap(),
        )
        .unwrap();
        PluginLifecycle::new(&store, &admission)
            .set_trust(&PluginId::parse("fixture").unwrap(), PluginTrustTier::Write)
            .unwrap();
        let worker = home.path().canonicalize().unwrap().join("worker");
        std::fs::write(&worker, b"#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o700)).unwrap();
        let registry = PluginInvocationRegistry::new();
        let token_path = home
            .path()
            .canonicalize()
            .unwrap()
            .join(".noko/plugins/state/fixture/token");
        RuntimeFixture {
            home,
            root,
            run,
            registry,
            worker,
            token_path,
            socket,
        }
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn run_pinned_uses_shared_registry_and_cancels() {
        let fixture = runtime_fixture().await;
        let RuntimeFixture {
            home: _home,
            root,
            run,
            registry,
            worker,
            token_path,
            socket: _socket,
        } = fixture;
        let cancel = CancellationToken::new();
        let runtime = PluginRuntime {
            registry: registry.clone(),
            executable: worker,
            cancel: cancel.clone(),
        };
        let worker_path = token_path.clone();
        let task = tokio::spawn(async move {
            super::dispatch(
                &root,
                "tui.plugin",
                &run,
                &Default::default(),
                Some(&runtime),
            )
            .await
        });
        let token = tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                if let Ok(token) = std::fs::read_to_string(&worker_path)
                    && !token.is_empty()
                {
                    break token;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await;
        let authenticated = token.as_ref().ok().is_some_and(|token| {
            registry
                .authenticate_plugin_socket(Some(token), std::time::Instant::now())
                .is_ok()
        });
        // Always cancel the worker even if it fails to produce its credential.
        cancel.cancel();
        let result = tokio::time::timeout(Duration::from_secs(10), task).await;
        let token = token.expect("plugin did not start");
        assert!(
            authenticated,
            "shared registry rejected the active plugin token"
        );
        assert!(
            result
                .expect("plugin cancellation timed out")
                .unwrap()
                .is_err()
        );
        assert!(
            registry
                .authenticate_plugin_socket(Some(&token), std::time::Instant::now())
                .is_err()
        );
        std::fs::remove_file(token_path).unwrap();
    }

    #[tokio::test]
    async fn install_distinguishes_local_paths_from_unresolved_identifiers() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap().join(".noko/app");
        std::fs::create_dir_all(&root).unwrap();
        let unresolved = dispatch(&root, "tui.plugin", &json!({"Install": {"id": "unknown"}}))
            .await
            .unwrap_err();
        assert!(unresolved.starts_with("PLUGIN_INSTALL_SOURCE_UNAVAILABLE"));
        let missing = home.path().join("missing-plugin");
        let local = dispatch(&root, "tui.plugin", &json!({"Install": {"id": missing}}))
            .await
            .unwrap_err();
        assert!(!local.starts_with("PLUGIN_INSTALL_SOURCE_UNAVAILABLE"));
    }
}

#[cfg(all(test, unix))]
mod catalog_tests;
