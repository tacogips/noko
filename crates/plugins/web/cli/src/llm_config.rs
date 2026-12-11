//! Resolve LLM configuration without accessing the process environment.
use std::{collections::BTreeMap, path::PathBuf};

pub(crate) fn options(
    args: &[String],
    env: &BTreeMap<String, String>,
) -> Result<(Vec<String>, serde_json::Value, Vec<String>), String> {
    let mut filtered = Vec::new();
    let mut forwarded = Vec::new();
    let mut path = None;
    let mut vendor = None;
    let mut model = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--config" | "--llm-vendor" | "--llm-model" => {
                let value = args
                    .get(i + 1)
                    .filter(|v| !v.is_empty() && !v.starts_with('-'))
                    .ok_or("missing LLM option value")?
                    .clone();
                forwarded.extend([args[i].clone(), value.clone()]);
                let slot = match args[i].as_str() {
                    "--config" => &mut path,
                    "--llm-vendor" => &mut vendor,
                    _ => &mut model,
                };
                if slot.replace(value).is_some() {
                    return Err("duplicate LLM option".into());
                }
                i += 2;
            }
            _ => {
                filtered.push(args[i].clone());
                i += 1;
            }
        }
    }
    let explicit = path.as_ref().map(PathBuf::from);
    let resolved = noko_plugin_web_core::config::resolve_path(explicit.as_deref(), env).ok();
    let mut config = match resolved {
        Some(path) if path.exists() => {
            noko_plugin_web_core::config::load(&path).map_err(|e| e.to_string())?
        }
        _ if explicit.is_some() => return Err("configuration file unavailable".into()),
        _ => serde_json::json!({}),
    };
    if vendor.is_some() || model.is_some() {
        let root = config.as_object_mut().ok_or("invalid configuration")?;
        let llm = root.entry("llm").or_insert_with(|| serde_json::json!({}));
        let llm = llm.as_object_mut().ok_or("invalid LLM configuration")?;
        if let Some(value) = vendor {
            llm.insert("vendor".into(), value.into());
        }
        if let Some(value) = model {
            llm.insert("model".into(), value.into());
        }
    }
    Ok((filtered, config, forwarded))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overrides_are_explicit_and_filtered() {
        let args = [
            "https://example.com",
            "--llm-vendor",
            "demo",
            "--llm-model",
            "model",
        ]
        .map(str::to_owned);
        let (args, config, forwarded) = options(&args, &BTreeMap::new()).unwrap();
        assert_eq!(forwarded, ["--llm-vendor", "demo", "--llm-model", "model"]);
        assert_eq!(args, ["https://example.com"]);
        assert_eq!(config["llm"]["vendor"], "demo");
        assert_eq!(config["llm"]["model"], "model");
        let repeated = ["--llm-model", "a", "--llm-model", "b"].map(str::to_owned);
        assert!(options(&repeated, &BTreeMap::new()).is_err());
        assert!(
            options(
                &["--llm-vendor".into(), "--llm-model".into()],
                &BTreeMap::new()
            )
            .is_err()
        );
    }
}
