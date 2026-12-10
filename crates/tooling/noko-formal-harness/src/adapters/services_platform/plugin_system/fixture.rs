use super::{AdapterError, string_list};
use serde_json::{Value, json};
pub(super) fn resolve_workflow_id(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin::lifecycle::{InstallOptions, PluginAdmission, PluginLifecycle};
    use noko_plugin::manifest::{Platform, PluginId};
    use noko_plugin::registry::PluginStore;
    use noko_plugin::resolution::{PluginResolutionError, PluginResolver, ResolvedWorkflowAction};
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let wf = args
        .get("wf")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("wf".into()))?;
    let records = args
        .get("reg")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("reg".into()))?;
    let root = super::fixture_tempdir()?;
    let store = PluginStore::create(&root.path().join("store")).map_err(|e| error(&e))?;
    let admission = PluginAdmission::new(
        Platform::LinuxX64,
        "1.0.0".parse().map_err(|e| error(&e))?,
        None,
    )
    .map_err(|e| error(&e))?;
    let lifecycle = PluginLifecycle::new(&store, &admission);
    // Exclusion precedes registry access, and excluded workflow IDs cannot be admitted in manifests.
    let excluded = [
        "kaiba/",
        "riela/calendar-",
        "riela/event-",
        "noko/apple-",
        "riela/apple-",
    ]
    .iter()
    .any(|prefix| wf.starts_with(prefix));
    if !excluded {
        for (index, record) in records.iter().enumerate() {
            let id = record
                .get("id")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError::Decode("id".into()))?;
            let actions = record
                .pointer("/manifest/actions")
                .and_then(Value::as_array)
                .ok_or_else(|| AdapterError::Decode("actions".into()))?;
            let source = root.path().join(format!("source-{index}"));
            std::fs::create_dir(&source).map_err(|e| error(&e))?;
            let mut manifest = format!("id={}\nname='Example'\nversion='1.0.0'\n", json!(id));
            for action in actions {
                let name = action
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or_else(|| AdapterError::Decode("name".into()))?;
                let executable = action
                    .get("pinnedExecutable")
                    .and_then(Value::as_str)
                    .ok_or_else(|| AdapterError::Decode("pinnedExecutable".into()))?;
                let workflows = string_list(action, "workflowIds")?;
                let scopes = string_list(action, "declaredHostScopes")?;
                if executable != "bin/run" {
                    return Err(AdapterError::Domain("resolver executable domain".into()));
                }
                manifest.push_str(&format!(
                    "[[actions]]\nname={}\nexecutable={}\nworkflow_ids={}\nhost_scopes={}\n",
                    json!(name),
                    json!(executable),
                    json!(workflows),
                    json!(scopes)
                ));
                let executable_path = source.join(executable);
                std::fs::create_dir_all(
                    executable_path
                        .parent()
                        .ok_or_else(|| AdapterError::Domain("executable path".into()))?,
                )
                .map_err(|e| error(&e))?;
                std::fs::write(&executable_path, b"fixture").map_err(|e| error(&e))?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(
                        &executable_path,
                        std::fs::Permissions::from_mode(0o700),
                    )
                    .map_err(|e| error(&e))?;
                }
            }
            std::fs::write(source.join("noko-plugin.toml"), manifest).map_err(|e| error(&e))?;
            let now = chrono::Utc::now();
            lifecycle
                .install_local(&source, now, InstallOptions::default())
                .map_err(|e| error(&e))?;
            if record.get("enabled").and_then(Value::as_bool) == Some(false) {
                lifecycle
                    .disable(
                        &PluginId::parse(id).map_err(|e| AdapterError::Domain(e.to_string()))?,
                        now,
                    )
                    .map_err(|e| error(&e))?;
            }
        }
    }
    match PluginResolver::new(&[&store], &admission).resolve(wf) {
        Ok(ResolvedWorkflowAction::External(result)) => {
            let executable = result
                .pinned_executable()
                .strip_prefix(result.plugin_root())
                .map_err(|e| AdapterError::Rust(e.to_string()))?
                .to_str()
                .ok_or_else(|| AdapterError::Rust("non-UTF-8 executable".into()))?;
            Ok(
                json!({"ok":{"pluginId":result.plugin_id().to_string(),"action":result.action_name(),"executable":executable,"scopes":result.declared_host_scopes()}}),
            )
        }
        Ok(ResolvedWorkflowAction::Builtin(_)) => Err(AdapterError::Domain(
            "built-in workflow outside shared domain".into(),
        )),
        Err(error) => {
            let kind = match error {
                PluginResolutionError::NotFound => "notFound",
                PluginResolutionError::Disabled => "disabled",
                PluginResolutionError::AmbiguousBinding => "ambiguous",
                PluginResolutionError::ExcludedIdentifier => "excluded",
                _ => {
                    return Err(AdapterError::Rust(format!(
                        "unexpected resolver error: {error:?}"
                    )));
                }
            };
            Ok(json!({"error":{"kind":kind,"fields":{}}}))
        }
    }
}
pub(super) fn apply_lifecycle(args: &Value) -> Result<Value, AdapterError> {
    lifecycle_fixture(args, false)
}
pub(super) fn uninstall_catalog_package(args: &Value) -> Result<Value, AdapterError> {
    lifecycle_fixture(args, true)
}
#[rustfmt::skip]
fn lifecycle_fixture(args: &Value, uninstall: bool) -> Result<Value, AdapterError> {
    use noko_plugin::lifecycle::{
        InstallOptions, LifecycleError, PluginAdmission, PluginLifecycle,
    };
    use noko_plugin::manifest::{Platform, PluginId};
    use noko_plugin::registry::{PluginSource, PluginStore};
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let record = args
        .get(if uninstall { "pkg" } else { "r" })
        .ok_or_else(|| AdapterError::Decode("record".into()))?;
    let kind = record
        .pointer(if uninstall {
            "/state/kind"
        } else {
            "/installKind/kind"
        })
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let id = record
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    if (!uninstall
        && (args.pointer("/op/kind").and_then(Value::as_str) != Some("update")
            || record.get("enabled").and_then(Value::as_bool) != Some(true)
            || record.get("sourceDirDeleted").and_then(Value::as_bool) != Some(false)))
        || !matches!(kind, "installed" | "linked" | "available")
        || (!uninstall && kind == "available")
        || record.pointer("/manifest/id").and_then(Value::as_str) != Some(id)
        || record
            .pointer("/manifest/actions")
            .and_then(Value::as_array)
            .is_none_or(|a| !a.is_empty())
        || record
            .pointer("/manifest/commands")
            .and_then(Value::as_array)
            .is_none_or(|a| !a.is_empty())
    {
        return Err(AdapterError::Domain("lifecycle fixture domain".into()));
    }
    let root = super::fixture_tempdir()?;
    let source = root.path().join("source");
    std::fs::create_dir(&source).map_err(|e| error(&e))?;
    std::fs::write(
        source.join("noko-plugin.toml"),
        format!("id={}\nname='Example'\nversion='1.0.0'\n", json!(id)),
    )
    .map_err(|e| error(&e))?;
    let store = PluginStore::create(&root.path().join("store")).map_err(|e| error(&e))?;
    let admission = PluginAdmission::new(
        Platform::LinuxX64,
        "1.0.0".parse().map_err(|e| error(&e))?,
        None,
    )
    .map_err(|e| error(&e))?;
    let lifecycle = PluginLifecycle::new(&store, &admission);
    let now = chrono::Utc::now();
    if kind == "linked" {
        lifecycle.link(&source, now).map_err(|e| error(&e))?;
    } else if kind == "installed" && uninstall {
        let uri = "https://example.invalid/plugin.nokopkg".parse().map_err(|e| error(&e))?;
        let bytes = std::fs::read(source.join("noko-plugin.toml")).map_err(|e| error(&e))?;
        lifecycle.install_catalog(&source, noko_plugin::lifecycle::CatalogInstall {
            source_uri: &uri,
            expected_manifest_digest: noko_plugin::registry::ManifestDigest::of(&bytes),
        }, now).map_err(|e| error(&e))?;
    } else if kind == "installed" {
        lifecycle.install_local(&source, now, InstallOptions::default()).map_err(|e| error(&e))?;
    }
    let plugin = PluginId::parse(id).map_err(|e| AdapterError::Domain(e.to_string()))?;
    if uninstall {
        return match lifecycle.uninstall(&plugin) {
            Ok(removed) if kind == "installed" => {
                let mut result = record.clone();
                result["id"] = json!(removed.id().to_string());
                result["state"] = json!({"kind":"available","fields":{"autoInstallSuppressed":store.auto_install_suppressed(removed.id()).map_err(|e| error(&e))?}});
                Ok(json!({"ok":result}))
            }
            Err(LifecycleError::WrongSourceKind) if kind == "linked" => {
                Ok(json!({"error":"linked"}))
            }
            Err(LifecycleError::NotRegistered) if kind == "available" => {
                Ok(json!({"error":"not installed"}))
            }
            other => Err(AdapterError::Rust(format!(
                "unexpected uninstall result: {other:?}"
            ))),
        };
    }
    match lifecycle.update_local(&plugin, &source, now, InstallOptions::default()) {
        Ok(updated) if source.exists() => {
            let mut result = record.clone();
            result["id"] = json!(updated.id().to_string());
            result["enabled"] = json!(updated.enabled());
            result["installKind"] = json!({"kind":match updated.source_kind() {
                PluginSource::Installed => "installed", PluginSource::Linked => "linked"
            },"fields":{}});
            Ok(json!({"ok":result}))
        }
        Err(LifecycleError::WrongSourceKind) if kind == "linked" && source.exists() => {
            Ok(json!({"error":"linked"}))
        }
        other => Err(AdapterError::Rust(format!(
            "unexpected lifecycle update result: {other:?}"
        ))),
    }
}
