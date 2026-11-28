//! Instance configuration and effective identity.
use super::{NodePatch, PatchError, resolve_patches};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EnvironmentSource {
    pub id: String,
    pub names: Vec<String>,
    pub command: Vec<String>,
    #[serde(default = "json_format")]
    pub format: EnvironmentFormat,
    #[serde(default = "timeout")]
    pub timeout_seconds: f64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum EnvironmentFormat {
    Json,
    Env0,
}
fn json_format() -> EnvironmentFormat {
    EnvironmentFormat::Json
}
fn timeout() -> f64 {
    30.0
}
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EnvironmentResolution {
    #[serde(default)]
    pub required: Vec<String>,
    #[serde(default)]
    pub sources: Vec<EnvironmentSource>,
}
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Configuration {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub working_directory: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub environment_file_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub environment_resolution: Option<EnvironmentResolution>,
    #[serde(default)]
    pub environment_variables: BTreeMap<String, String>,
    #[serde(default)]
    pub default_variables: Map<String, Value>,
    #[serde(default)]
    pub node_patches: BTreeMap<String, NodePatch>,
}
impl Configuration {
    /// Merge per-field patches and per-key maps without modifying either source.
    pub fn merge(&self, later: &Self) -> Self {
        let mut result = self.clone();
        if later.working_directory.is_some() {
            result
                .working_directory
                .clone_from(&later.working_directory);
        }
        if later.environment_file_path.is_some() {
            result
                .environment_file_path
                .clone_from(&later.environment_file_path);
        }
        if later.environment_resolution.is_some() {
            result
                .environment_resolution
                .clone_from(&later.environment_resolution);
        }
        result
            .environment_variables
            .extend(later.environment_variables.clone());
        result
            .default_variables
            .extend(later.default_variables.clone());
        for (id, patch) in &later.node_patches {
            let previous = result.node_patches.entry(id.clone()).or_default();
            *previous = previous.merge(patch);
        }
        result
    }
    /// Session projection omits environment resolution instructions and empty maps.
    pub fn session_projection(&self) -> Value {
        let mut result = Map::new();
        if let Some(value) = &self.working_directory {
            result.insert("workingDirectory".into(), json!(value));
        }
        if let Some(value) = &self.environment_file_path {
            result.insert("environmentFilePath".into(), json!(value));
        }
        if !self.environment_variables.is_empty() {
            result.insert(
                "environmentVariables".into(),
                json!(self.environment_variables),
            );
        }
        if !self.default_variables.is_empty() {
            result.insert("defaultVariables".into(), json!(self.default_variables));
        }
        let patches: BTreeMap<_, _> = self
            .node_patches
            .iter()
            .filter(|(_, p)| **p != NodePatch::default())
            .collect();
        if !patches.is_empty() {
            result.insert("nodePatches".into(), json!(patches));
        }
        Value::Object(result)
    }
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Definition {
    pub identity: String,
    pub workflow_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default)]
    pub configuration: Configuration,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Default,
    Named,
    Ephemeral,
}
#[derive(Debug, Clone, PartialEq)]
pub struct Effective {
    pub identity: String,
    pub kind: Kind,
    pub base_identity: Option<String>,
    pub configuration: Configuration,
}
/// Resolve a default or named instance with run variables and node overrides.
pub fn resolve(
    base: Option<&Definition>,
    run_variables: Map<String, Value>,
    run_patches: BTreeMap<String, NodePatch>,
    payloads: &BTreeMap<String, Value>,
) -> Result<(Effective, BTreeMap<String, Value>), PatchError> {
    let identity = base.map_or("default", |d| d.identity.as_str());
    let config = base.map_or_else(Configuration::default, |d| d.configuration.clone());
    let ephemeral = !run_variables.is_empty() || !run_patches.is_empty();
    let patched = resolve_patches(&config.node_patches, &run_patches, payloads)?;
    let overlay = Configuration {
        default_variables: run_variables,
        node_patches: run_patches,
        ..Configuration::default()
    };
    Ok((
        Effective {
            identity: if ephemeral {
                format!("{identity}+overrides")
            } else {
                identity.into()
            },
            kind: if ephemeral {
                Kind::Ephemeral
            } else if base.is_some() {
                Kind::Named
            } else {
                Kind::Default
            },
            base_identity: ephemeral.then(|| identity.to_owned()),
            configuration: config.merge(&overlay),
        },
        patched,
    ))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resolves_ephemeral_with_merged_variables_and_projection() {
        let base = Definition {
            identity: "dev".into(),
            workflow_id: "w".into(),
            source_identity: None,
            display_name: None,
            configuration: Configuration {
                default_variables: Map::from_iter([("a".into(), json!(1))]),
                environment_resolution: Some(EnvironmentResolution::default()),
                ..Configuration::default()
            },
        };
        let (effective, _) = resolve(
            Some(&base),
            Map::from_iter([("b".into(), json!(2))]),
            BTreeMap::new(),
            &BTreeMap::new(),
        )
        .unwrap();
        assert_eq!(effective.identity, "dev+overrides");
        assert_eq!(effective.base_identity.as_deref(), Some("dev"));
        assert_eq!(effective.configuration.default_variables.len(), 2);
        assert!(
            effective
                .configuration
                .session_projection()
                .get("environmentResolution")
                .is_none()
        );
    }
}
