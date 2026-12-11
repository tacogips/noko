//! Bridge the pure execution-policy merger into the formal model's JSON domain.
use crate::adapter::AdapterError;
use serde_json::{Value, json};
use toml::{Value as TomlValue, map::Map};

fn config(input: &Value) -> Result<Map<String, TomlValue>, AdapterError> {
    let rules: Vec<Vec<String>> = serde_json::from_value(
        input
            .get("deniedCommands")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("deniedCommands".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let rules = rules
        .into_iter()
        .map(|rule| {
            let text = rule.join(" ");
            if !noko_plugin::exec_config::valid_rule(&text) {
                return Err(AdapterError::Domain("invalid denied_commands".into()));
            }
            Ok(TomlValue::String(text))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let auto = input
        .get("autoInstall")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("autoInstall".into()))?;
    let mut exec = Map::new();
    exec.insert("denied_commands".into(), TomlValue::Array(rules));
    exec.insert("auto_install".into(), TomlValue::Boolean(auto));
    let mut plugin = Map::new();
    plugin.insert("exec".into(), TomlValue::Table(exec));
    let mut root = Map::new();
    root.insert("plugin".into(), TomlValue::Table(plugin));
    Ok(root)
}

pub(super) fn effective_exec_config(args: &Value) -> Result<Value, AdapterError> {
    let user = args
        .get("userCfg")
        .ok_or_else(|| AdapterError::Decode("userCfg".into()))?;
    let project = args
        .get("projectCfg")
        .ok_or_else(|| AdapterError::Decode("projectCfg".into()))?;
    let offline = args
        .get("offlineFlag")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("offlineFlag".into()))?;
    let merged = noko_plugin::exec_config::effective(config(user)?, &config(project)?)
        .map_err(AdapterError::Domain)?;
    let exec = merged
        .get("plugin")
        .and_then(TomlValue::as_table)
        .and_then(|p| p.get("exec"))
        .and_then(TomlValue::as_table)
        .ok_or_else(|| AdapterError::Rust("missing merged exec config".into()))?;
    let rules = exec
        .get("denied_commands")
        .and_then(TomlValue::as_array)
        .ok_or_else(|| AdapterError::Rust("missing merged rules".into()))?
        .iter()
        .map(|rule| {
            rule.as_str()
                .map(|text| text.split(' ').collect::<Vec<_>>())
                .ok_or_else(|| AdapterError::Rust("invalid merged rule".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let auto = exec
        .get("auto_install")
        .and_then(TomlValue::as_bool)
        .ok_or_else(|| AdapterError::Rust("invalid merged auto_install".into()))?;
    let sandbox = user
        .get("sandbox")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("sandbox".into()))?;
    let releases = user
        .get("unsandboxedReleases")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("unsandboxedReleases".into()))?;
    Ok(
        json!({"deniedCommands":rules,"autoInstall":auto && !offline,"sandbox":sandbox,"unsandboxedReleases":releases}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn deduplicates_project_and_preserves_offline_restriction() {
        let cfg = json!({"deniedCommands":[["delete"]],"autoInstall":true,"sandbox":true,"unsandboxedReleases":[]});
        let project = json!({"deniedCommands":[["delete"],["remove"],["remove"]],"autoInstall":true,"sandbox":true,"unsandboxedReleases":[]});
        let result =
            effective_exec_config(&json!({"userCfg":cfg,"projectCfg":project,"offlineFlag":true}))
                .unwrap();
        assert_eq!(result["deniedCommands"], json!([["delete"], ["remove"]]));
        assert_eq!(result["autoInstall"], false);
    }
    #[test]
    fn rejects_invalid_types() {
        assert!(config(&json!({"deniedCommands": "delete", "autoInstall":true})).is_err());
        assert!(config(&json!({"deniedCommands": [], "autoInstall":"yes"})).is_err());
    }
}
