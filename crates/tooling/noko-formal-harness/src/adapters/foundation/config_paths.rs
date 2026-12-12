use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_cliargs::config_paths::{
    ConfigFile, ConfigLocation, ConfigPathError, ConfigPathSource, DefaultContainerConfig,
    ResolvedRuntimePaths, is_valid_abs_path, resolve_config_path, resolve_runtime_paths,
};
use serde_json::{Value, json};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Foundation.ConfigPaths",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}

pub const ENTRIES: &[AdapterEntry] = &[
    direct!("isValidAbsPath", is_valid_abs_path_adapter),
    direct!("resolveConfigPath", resolve_config_path_adapter),
    direct!("resolveRuntimePaths", resolve_runtime_paths_adapter),
];

fn err(key: &str) -> AdapterError {
    AdapterError::Decode(key.into())
}

fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v.get(k).and_then(Value::as_str).ok_or_else(|| err(k))
}

fn opt_string(v: &Value, k: &str) -> Result<Option<String>, AdapterError> {
    match v.get(k) {
        Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        _ => Err(err(k)),
    }
}

fn encode_error(e: ConfigPathError) -> Value {
    let name = match e {
        ConfigPathError::InvalidXdgConfigHome(_) => "invalidXdg",
        ConfigPathError::MissingOrInvalidHome => "missingHome",
        ConfigPathError::InvalidAbsolutePath { .. }
        | ConfigPathError::InvalidUrl { .. }
        | ConfigPathError::InvalidDefaultContainer(_) => "invalidPath",
    };
    json!({"error": name})
}

fn encode_location(loc: ConfigLocation) -> Value {
    let source = match loc.source {
        ConfigPathSource::Xdg => "xdg",
        ConfigPathSource::Home => "home",
    };
    json!({"ok": {"path": loc.path.to_string_lossy(), "source": source}})
}

fn encode_container(c: &DefaultContainerConfig) -> Value {
    json!({
        "profile": c.profile,
        "runtime": c.runtime,
        "image": c.image,
    })
}

fn encode_paths(p: ResolvedRuntimePaths) -> Value {
    json!({"ok": {
        "database": p.database.to_string_lossy(),
        "artifactRoot": p.artifact_root.to_string_lossy(),
        "eventRoot": p.event_root.to_string_lossy(),
        "webAuthRoot": p.web_auth_root.to_string_lossy(),
        "pluginCatalogUrl": p.plugin_catalog_url,
        "gitExecutable": p.git_executable.map(|v| v.to_string_lossy().into_owned()),
        "voiceHelperPath": p.voice_helper_path.map(|v| v.to_string_lossy().into_owned()),
        "defaultContainer": encode_container(&p.default_container),
    }})
}

fn decode_container(v: &Value) -> Result<DefaultContainerConfig, AdapterError> {
    Ok(DefaultContainerConfig {
        profile: opt_string(v, "profile")?,
        runtime: opt_string(v, "runtime")?,
        image: opt_string(v, "image")?,
    })
}

fn decode_config(v: &Value) -> Result<ConfigFile, AdapterError> {
    let dc = v
        .get("defaultContainer")
        .ok_or_else(|| err("defaultContainer"))?;
    Ok(ConfigFile {
        database: opt_string(v, "database")?,
        artifact_root: opt_string(v, "artifactRoot")?,
        event_root: opt_string(v, "eventRoot")?,
        web_auth_root: opt_string(v, "webAuthRoot")?,
        plugin_catalog_url: opt_string(v, "pluginCatalogUrl")?,
        git_executable: opt_string(v, "gitExecutable")?,
        voice_helper_path: opt_string(v, "voiceHelperPath")?,
        default_container: decode_container(dc)?,
    })
}

fn is_valid_abs_path_adapter(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(is_valid_abs_path(string(v, "path")?)))
}

fn resolve_config_path_adapter(v: &Value) -> Result<Value, AdapterError> {
    let xdg = opt_string(v, "xdgConfigHome")?;
    let home = opt_string(v, "home")?;
    Ok(match resolve_config_path(xdg.as_deref(), home.as_deref()) {
        Ok(loc) => encode_location(loc),
        Err(e) => encode_error(e),
    })
}

fn resolve_runtime_paths_adapter(v: &Value) -> Result<Value, AdapterError> {
    let home = string(v, "home")?;
    let cfg = match v.get("config") {
        Some(Value::Null) => None,
        Some(obj @ Value::Object(_)) => Some(decode_config(obj)?),
        _ => return Err(err("config")),
    };
    Ok(match resolve_runtime_paths(home, cfg.as_ref()) {
        Ok(paths) => encode_paths(paths),
        Err(e) => encode_error(e),
    })
}
