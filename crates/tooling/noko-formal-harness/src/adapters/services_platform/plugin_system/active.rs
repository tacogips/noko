use crate::adapter::AdapterError;
use noko_plugin::lifecycle::{InstallOptions, PluginAdmission, PluginLifecycle};
use noko_plugin::manifest::{Platform, PluginId, PluginManifest};
use noko_plugin::registry::PluginStore;
use noko_plugin::resolution::{AvailableCommandPackage, PluginResolutionError, PluginResolver};
use serde_json::{Value, json};

pub(super) fn is_package_active(args: &Value) -> Result<Value, AdapterError> {
    let state = args
        .pointer("/pkg/state")
        .ok_or_else(|| AdapterError::Decode("state".into()))?;
    let kind = state
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let field = if kind == "available" {
        "autoInstallSuppressed"
    } else {
        "enabled"
    };
    let value = state
        .pointer(&format!("/fields/{field}"))
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(field.into()))?;
    let error = |e: &dyn std::fmt::Display| AdapterError::Rust(e.to_string());
    let root = super::fixture_tempdir()?;
    let source = root.path().join("source");
    std::fs::create_dir(&source).map_err(|e| error(&e))?;
    let text = "id='example'\nname='Example'\nversion='1.0.0'\n[[commands]]\nname='inspect'\nexecutable='run'\n";
    std::fs::write(source.join("noko-plugin.toml"), text).map_err(|e| error(&e))?;
    std::fs::write(source.join("run"), b"fixture").map_err(|e| error(&e))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(source.join("run"), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| error(&e))?;
    }
    let store = PluginStore::create(&root.path().join("store")).map_err(|e| error(&e))?;
    let admission = PluginAdmission::new(
        Platform::LinuxX64,
        "1.0.0".parse().map_err(|e| error(&e))?,
        None,
    )
    .map_err(|e| error(&e))?;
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
        "available" => (),
        _ => return Err(AdapterError::Decode("state kind".into())),
    }
    if kind != "available" && !value {
        lifecycle
            .disable(&PluginId::parse("example").map_err(|e| error(&e))?, now)
            .map_err(|e| error(&e))?;
    }
    let manifest = PluginManifest::parse(text).map_err(|e| error(&e))?;
    let packages = if kind == "available" {
        vec![AvailableCommandPackage {
            store: &store,
            manifest: &manifest,
            auto_install_suppressed: value,
        }]
    } else {
        vec![]
    };
    let stores = [&store];
    let result = PluginResolver::new(&stores, &admission)
        .resolve_command_with_available("inspect", &packages);
    match result {
        Ok(_) => Ok(json!(true)),
        Err(PluginResolutionError::Disabled) => Ok(json!(false)),
        Err(e) => Err(AdapterError::Rust(format!(
            "unexpected command resolution: {e:?}"
        ))),
    }
}
