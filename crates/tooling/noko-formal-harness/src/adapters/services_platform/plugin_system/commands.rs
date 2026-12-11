use crate::adapter::AdapterError;
use noko_plugin::lifecycle::{InstallOptions, PluginAdmission, PluginLifecycle};
use noko_plugin::manifest::{Platform, PluginId, PluginManifest};
use noko_plugin::registry::PluginStore;
use noko_plugin::resolution::{
    AvailableCommandPackage, PluginResolutionError, PluginResolver, ResolvedExecTarget,
};
use serde_json::{Value, json};

fn run(args: &Value, matches_only: bool) -> Result<Value, AdapterError> {
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let command = args
        .get("cmdName")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("cmdName".into()))?;
    let one;
    let packages = if matches_only {
        one = vec![
            args.get("pkg")
                .ok_or_else(|| AdapterError::Decode("pkg".into()))?
                .clone(),
        ];
        &one
    } else {
        args.get("catalog")
            .and_then(Value::as_array)
            .ok_or_else(|| AdapterError::Decode("catalog".into()))?
    };
    let root = super::fixture_tempdir()?;
    let admission = PluginAdmission::new(
        Platform::LinuxX64,
        "1.0.0".parse().map_err(|e| error(&e))?,
        None,
    )
    .map_err(|e| error(&e))?;
    let mut manifests = Vec::new();
    let mut suppressions = Vec::new();
    let mut stores = Vec::new();
    for (index, pkg) in packages.iter().enumerate() {
        let id = pkg
            .get("id")
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode("id".into()))?;
        let commands = pkg
            .pointer("/manifest/commands")
            .and_then(Value::as_array)
            .ok_or_else(|| AdapterError::Decode("commands".into()))?;
        if pkg.pointer("/manifest/id").and_then(Value::as_str) != Some(id)
            || pkg.pointer("/release/pluginId").and_then(Value::as_str) != Some(id)
            || commands.len() != 1
            || commands[0].get("name").and_then(Value::as_str).is_none()
            || commands[0].get("pinnedExecutable").and_then(Value::as_str) != Some("run")
            || commands[0].get("declaredHostScopes") != Some(&json!([]))
            || commands[0].get("fixedArgs") != Some(&json!([]))
            || commands[0].get("timeoutSeconds") != Some(&json!("120"))
        {
            return Err(AdapterError::Domain(
                "available command fixture domain".into(),
            ));
        }
        let name = commands[0]["name"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("name".into()))?;
        let text = format!(
            "id={}\nname='Example'\nversion='1.0.0'\n[[commands]]\nname={}\nexecutable='run'\n",
            json!(id),
            json!(name)
        );
        let manifest =
            PluginManifest::parse(&text).map_err(|e| AdapterError::Domain(e.to_string()))?;
        let store = PluginStore::create(&root.path().join(format!("store-{index}")))
            .map_err(|e| error(&e))?;
        let kind = pkg
            .pointer("/state/kind")
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode("state".into()))?;
        if !matches_only && kind != "available" {
            let source = root.path().join(format!("source-{index}"));
            std::fs::create_dir(&source).map_err(|e| error(&e))?;
            std::fs::write(source.join("noko-plugin.toml"), &text).map_err(|e| error(&e))?;
            std::fs::write(source.join("run"), b"fixture").map_err(|e| error(&e))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(
                    source.join("run"),
                    std::fs::Permissions::from_mode(0o700),
                )
                .map_err(|e| error(&e))?;
            }
            let lifecycle = PluginLifecycle::new(&store, &admission);
            let now = chrono::Utc::now();
            match kind {
                "installed" => {
                    lifecycle
                        .install_local(&source, now, InstallOptions::default())
                        .map_err(|e| error(&e))?;
                }
                "linked" => {
                    lifecycle.link(&source, now).map_err(|e| error(&e))?;
                }
                _ => return Err(AdapterError::Decode("state kind".into())),
            }
            let enabled = pkg
                .pointer("/state/fields/enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| AdapterError::Decode("enabled".into()))?;
            if !enabled {
                lifecycle
                    .disable(&PluginId::parse(id).map_err(|e| error(&e))?, now)
                    .map_err(|e| error(&e))?;
            }
        }
        let available = matches_only || kind == "available";
        let suppressed = if !matches_only && kind == "available" {
            pkg.pointer("/state/fields/autoInstallSuppressed")
                .and_then(Value::as_bool)
                .ok_or_else(|| AdapterError::Decode("autoInstallSuppressed".into()))?
        } else {
            false
        };
        suppressions.push((available, suppressed));
        stores.push(store);
        manifests.push(manifest);
    }
    let available: Vec<_> = manifests
        .iter()
        .enumerate()
        .zip(suppressions)
        .filter_map(
            |((index, manifest), (available, auto_install_suppressed))| {
                let store_index = packages
                    .iter()
                    .position(|pkg| {
                        pkg.get("id") == packages[index].get("id")
                            && pkg.pointer("/state/kind").and_then(Value::as_str)
                                != Some("available")
                    })
                    .unwrap_or(index);
                let store = &stores[store_index];
                available.then_some(AvailableCommandPackage {
                    store,
                    manifest,
                    auto_install_suppressed,
                })
            },
        )
        .collect();
    let store_refs: Vec<_> = stores.iter().collect();
    let result = PluginResolver::new(&store_refs, &admission)
        .resolve_command_with_available(command, &available);
    match result {
        Ok(ResolvedExecTarget::Available { package, .. }) => {
            let pkg = packages
                .iter()
                .find(|p| {
                    p.get("id").and_then(Value::as_str) == Some(package.manifest.id().as_str())
                        && (matches_only
                            || p.pointer("/state/kind").and_then(Value::as_str)
                                == Some("available"))
                })
                .ok_or_else(|| AdapterError::Rust("resolved unknown package".into()))?;
            let target = json!({"pkg":pkg,"cmd":pkg["manifest"]["commands"][0]});
            Ok(if matches_only {
                json!([target])
            } else {
                json!({"ok":target})
            })
        }
        Ok(ResolvedExecTarget::Installed(result)) => {
            let pkg = packages
                .iter()
                .find(|p| {
                    p.get("id").and_then(Value::as_str) == Some(result.plugin_id().as_str())
                        && p.pointer("/state/kind").and_then(Value::as_str) != Some("available")
                })
                .ok_or_else(|| AdapterError::Rust("resolved unknown package".into()))?;
            Ok(json!({"ok":{"pkg":pkg,"cmd":pkg["manifest"]["commands"][0]}}))
        }
        Err(PluginResolutionError::NotFound) if matches_only => Ok(json!([])),
        Err(e) if !matches_only => {
            let kind = match e {
                PluginResolutionError::NotFound => "notFound",
                PluginResolutionError::Disabled => "disabled",
                PluginResolutionError::AmbiguousBinding => "ambiguous",
                PluginResolutionError::ExcludedIdentifier => "excluded",
                _ => {
                    return Err(AdapterError::Rust(format!(
                        "unexpected command resolution: {e:?}"
                    )));
                }
            };
            Ok(json!({"error":{"kind":kind,"fields":{}}}))
        }
        _ => Err(AdapterError::Rust("unexpected command resolution".into())),
    }
}
pub(super) fn resolve_exec(args: &Value) -> Result<Value, AdapterError> {
    run(args, false)
}
pub(super) fn package_matches(args: &Value) -> Result<Value, AdapterError> {
    run(args, true)
}

// Production registration shadows an available entry for the same store and ID.
pub(super) fn shadow_diverges(args: &Value) -> bool {
    let Some(catalog) = args.get("catalog").and_then(Value::as_array) else {
        return false;
    };
    if catalog.len() != 2 || args.get("cmdName") != Some(&json!("inspect")) {
        return false;
    }
    let a = &catalog[0];
    let b = &catalog[1];
    a.get("id") == b.get("id")
        && a.pointer("/state/kind").and_then(Value::as_str) == Some("installed")
        && a.pointer("/state/fields/enabled") == Some(&json!(true))
        && b.pointer("/state/kind").and_then(Value::as_str) == Some("available")
        && b.pointer("/state/fields/autoInstallSuppressed") == Some(&json!(false))
}
pub(super) fn shadow_divergence(args: &Value, rust: &Value, oracle: &Value) -> bool {
    let pkg = &args["catalog"][0];
    rust == &json!({"ok":{"pkg":pkg,"cmd":pkg["manifest"]["commands"][0]}})
        && oracle == &json!({"error":{"kind":"ambiguous","fields":{}}})
}
