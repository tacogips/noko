use super::RegistryService;
use crate::mutable::MutableError;
use noko_fsafe::Root;
use noko_redact::Redactor;
use serde_json::Value;
use std::{
    fmt::Write,
    path::{Component, Path},
};

const LIMIT: u64 = 512 * 1024;

/// Safe editor projection of file-backed node settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EditorNodeSettings {
    pub asset_revision: String,
    pub prompt: Option<String>,
    pub model: Option<String>,
    pub prompt_hidden: bool,
    pub model_hidden: bool,
}
fn digest(data: &[u8]) -> String {
    let mut s = String::with_capacity(64);
    for byte in ring::digest::digest(&ring::digest::SHA256, data).as_ref() {
        let _ = write!(s, "{byte:02x}");
    }
    s
}
fn read(root: &Root, path: &str) -> Result<Vec<u8>, MutableError> {
    if path.is_empty()
        || path.contains('\\')
        || path.contains('\0')
        || !Path::new(path)
            .components()
            .all(|c| matches!(c, Component::Normal(_)))
        || path
            .split('/')
            .any(|c| c.is_empty() || c == "." || c == "..")
    {
        return Err(MutableError::Invalid);
    }
    Ok(root.read_file(path, LIMIT)?)
}
struct Asset {
    definition: Value,
    index: usize,
    collection: &'static str,
    payload: Value,
    revision: String,
    prompt: Option<String>,
    model: Option<String>,
}
fn asset(root: &Root, bytes: &[u8], node_id: &str) -> Result<Asset, MutableError> {
    let definition: Value = serde_json::from_slice(bytes)?;
    let (collection, nodes, index) = ["nodes", "nodeRegistry"]
        .into_iter()
        .find_map(|collection| {
            let nodes = definition.get(collection)?.as_array()?;
            let index = nodes.iter().position(|node| {
                node.get("id").and_then(Value::as_str) == Some(node_id)
                    && node.get("nodeFile").and_then(Value::as_str).is_some()
            })?;
            Some((collection, nodes, index))
        })
        .ok_or(MutableError::Invalid)?;
    let path = nodes[index]
        .get("nodeFile")
        .and_then(Value::as_str)
        .ok_or(MutableError::Invalid)?;
    let node_bytes = read(root, path)?;
    let payload: Value = serde_json::from_slice(&node_bytes)?;
    if !payload.is_object()
        || ["executionBackend", "promptTemplate", "promptTemplateFile"]
            .iter()
            .all(|k| payload.get(k).is_none())
    {
        return Err(MutableError::Invalid);
    }
    let mut prompt_bytes = Vec::new();
    let prompt = if let Some(path) = payload.get("promptTemplateFile").and_then(Value::as_str) {
        prompt_bytes = read(root, path)?;
        Some(String::from_utf8(prompt_bytes.clone()).map_err(|_| MutableError::Invalid)?)
    } else {
        payload
            .get("promptTemplate")
            .and_then(Value::as_str)
            .map(str::to_owned)
    };
    let model = payload
        .get("model")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let revision = digest(format!("{}:{}", digest(&node_bytes), digest(&prompt_bytes)).as_bytes());
    Ok(Asset {
        definition,
        index,
        collection,
        payload,
        revision,
        prompt,
        model,
    })
}
fn visible(value: Option<String>, redactor: &Redactor) -> (Option<String>, bool) {
    match value {
        Some(v) if redactor.redact_str(&v) != v || v.chars().count() > 4096 => (None, true),
        other => (other, false),
    }
}
impl RegistryService {
    /// Read an editor projection only for the requested definition revision.
    pub fn editor_node_settings(
        &self,
        workflow_id: &str,
        node_id: &str,
        expected_revision: &str,
        redactor: &Redactor,
        active: &impl Fn(&str) -> bool,
    ) -> Result<EditorNodeSettings, MutableError> {
        let opened = self.registry.open(workflow_id, active)?;
        if opened.definition_revision != expected_revision {
            return Err(MutableError::RegistryConflict);
        }
        let root = opened
            .bundle
            .pinned_execution
            .as_ref()
            .ok_or(MutableError::Invalid)?
            .open_dir(workflow_id)?;
        let bytes = root.read_file("workflow.json", LIMIT)?;
        let asset = asset(&root, &bytes, node_id)?;
        let (prompt, prompt_hidden) = visible(asset.prompt, redactor);
        let (model, model_hidden) = visible(asset.model, redactor);
        Ok(EditorNodeSettings {
            asset_revision: asset.revision,
            prompt,
            model,
            prompt_hidden,
            model_hidden,
        })
    }
    /// Copy edited node settings into a hashed new asset and update the workflow reference.
    #[allow(clippy::too_many_arguments)]
    pub fn update_editor_node_settings(
        &self,
        workflow_id: &str,
        node_id: &str,
        expected_revision: &str,
        expected_asset_revision: &str,
        prompt: Option<&str>,
        model: Option<&str>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<String, MutableError> {
        self.registry.update_bundle_definition(
            workflow_id,
            expected_revision,
            active,
            &|bytes, root| {
                let mut asset = asset(root, bytes, node_id)?;
                if asset.revision != expected_asset_revision {
                    return Err(MutableError::RegistryConflict);
                }
                if prompt.is_none() && model.is_none() {
                    return Err(MutableError::Invalid);
                }
                let payload = asset.payload.as_object_mut().ok_or(MutableError::Invalid)?;
                if let Some(prompt) = prompt {
                    payload.insert("promptTemplate".into(), Value::String(prompt.into()));
                    payload.remove("promptTemplateFile");
                }
                if let Some(model) = model {
                    if model.is_empty() {
                        payload.remove("model");
                    } else {
                        payload.insert("model".into(), Value::String(model.into()));
                    }
                }
                let data = canonical_bytes(&mut asset.payload)?;
                if data.len() as u64 > LIMIT {
                    return Err(MutableError::Invalid);
                }
                let name = format!("editor-node-{}.json", digest(&data));
                if root.names_at("")?.contains(&name) {
                    if read(root, &name)? != data {
                        return Err(MutableError::Invalid);
                    }
                } else {
                    root.write_atomic(&name, &data, 0o600)?;
                }
                let node = asset
                    .definition
                    .get_mut(asset.collection)
                    .and_then(Value::as_array_mut)
                    .and_then(|nodes| nodes.get_mut(asset.index))
                    .and_then(Value::as_object_mut)
                    .ok_or(MutableError::Invalid)?;
                node.insert("nodeFile".into(), Value::String(name));
                Ok(canonical_bytes(&mut asset.definition)?)
            },
        )
    }
}

fn canonical_bytes(value: &mut Value) -> Result<Vec<u8>, serde_json::Error> {
    value.sort_all_objects();
    serde_json::to_vec(value)
}

#[cfg(test)]
mod canonical_editor_tests {
    #[test]
    fn sorts_nested_editor_objects() {
        let mut value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::canonical_bytes(&mut value).unwrap(),
            br#"{"a":0,"z":{"a":2,"z":1}}"#
        );
    }
}
