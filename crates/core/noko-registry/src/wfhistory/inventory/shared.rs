//! Capture the files needed by cross-workflow node references.
use super::{
    BundleIdentity, FileMetadata, HistorySourceKind, InventoryError, InventoryFile, Root, sha256,
    valid_path,
};
use crate::wfhistory::identity::HistoryScope;
use noko_fsafe::FileKind;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

type Reference = (String, String);

fn references(value: &Value, out: &mut Vec<Reference>) {
    match value {
        Value::Object(map) => {
            for (key, child) in map {
                if key == "nodeRef"
                    && let Some(obj) = child.as_object()
                    && let (Some(workflow), Some(node)) = (
                        obj.get("workflowId").and_then(Value::as_str),
                        obj.get("nodeId").and_then(Value::as_str),
                    )
                {
                    out.push((workflow.into(), node.into()));
                }
                references(child, out);
            }
        }
        Value::Array(values) => {
            for child in values {
                references(child, out);
            }
        }
        _ => (),
    }
}
fn file_references(value: &Value, out: &mut BTreeSet<String>) {
    match value {
        Value::Object(map) => {
            for (key, child) in map {
                if matches!(
                    key.as_str(),
                    "promptTemplateFile"
                        | "systemPromptTemplateFile"
                        | "sessionStartPromptTemplateFile"
                        | "scriptPath"
                        | "containerfilePath"
                        | "sourcePath"
                ) && let Some(path) = child.as_str()
                {
                    out.insert(path.into());
                }
                file_references(child, out);
            }
        }
        Value::Array(values) => {
            for child in values {
                file_references(child, out);
            }
        }
        _ => (),
    }
}

pub(super) fn collect(
    target: &BundleIdentity,
    ownership: &Root,
    capture: &Root,
    workflow_bytes: &[u8],
) -> Result<Vec<InventoryFile>, InventoryError> {
    if target.source_kind != HistorySourceKind::AuthoredWorkflow {
        return Ok(Vec::new());
    }
    let declaration: Value = serde_json::from_slice(workflow_bytes)?;
    let mut refs = Vec::new();
    references(&declaration, &mut refs);
    if refs.is_empty() {
        return Ok(Vec::new());
    }
    let path = if target.source_scope == HistoryScope::Direct {
        Path::new(&target.ownership_root)
    } else {
        Path::new(&target.workflow_directory)
            .parent()
            .ok_or(InventoryError::Invalid)?
    };
    let source = Root::open(path, true, None)?;
    if target.source_scope == HistoryScope::Direct {
        if source.identity() != ownership.identity() {
            return Err(InventoryError::Invalid);
        }
    } else {
        let workflow = Path::new(&target.workflow_directory);
        let relative = workflow
            .strip_prefix(path)
            .map_err(|_| InventoryError::Invalid)?
            .to_str()
            .ok_or(InventoryError::Invalid)?;
        let actual = Root::open(workflow, true, None)?;
        if source.open_dir(relative)?.identity() != actual.identity() {
            return Err(InventoryError::Invalid);
        }
    }
    capture.mkdir_at("dependencies", 0o700)?;
    let mut collector = Collector {
        source: &source,
        capture,
        copied: BTreeSet::new(),
        files: BTreeMap::new(),
    };
    for reference in refs {
        collector.visit(&reference, &mut BTreeSet::new())?;
    }
    if Root::open(path, true, None)?.identity() != source.identity()
        || Root::open(Path::new(&target.ownership_root), true, None)?.identity()
            != ownership.identity()
    {
        return Err(InventoryError::Invalid);
    }
    Ok(collector.files.into_values().collect())
}
struct Collector<'a> {
    source: &'a Root,
    capture: &'a Root,
    copied: BTreeSet<String>,
    files: BTreeMap<String, InventoryFile>,
}
impl Collector<'_> {
    fn read(&mut self, workflow: &str, path: &str) -> Result<Vec<u8>, InventoryError> {
        if !valid_path(workflow) || workflow.contains('/') || !valid_path(path) {
            return Err(InventoryError::Invalid);
        }
        if self.copied.insert(workflow.into()) {
            self.source
                .copy_tree(workflow, self.capture, &format!("dependencies/{workflow}"))?;
        }
        let root = self.capture.open_dir(&format!("dependencies/{workflow}"))?;
        let info = root.stat_at(path)?.info;
        if info.kind != FileKind::Regular {
            return Err(InventoryError::Invalid);
        }
        let bytes = root.read_file(path, u64::MAX - 1)?;
        let virtual_path = format!(".noko-shared-nodes/{workflow}/{path}");
        let metadata = FileMetadata {
            relative_path: virtual_path.clone(),
            content_digest: sha256(&bytes),
            byte_count: bytes.len(),
            artifact_kind: "shared-node".into(),
            executable: info.mode & 0o111 != 0,
        };
        let file = InventoryFile {
            metadata,
            bytes: bytes.clone(),
        };
        if self
            .files
            .get(&virtual_path)
            .is_some_and(|old| old != &file)
        {
            return Err(InventoryError::Invalid);
        }
        self.files.insert(virtual_path, file);
        Ok(bytes)
    }
    fn visit(
        &mut self,
        reference: &Reference,
        stack: &mut BTreeSet<Reference>,
    ) -> Result<(), InventoryError> {
        let (workflow, node_id) = reference;
        if !valid_path(node_id) || node_id.contains('/') || !stack.insert(reference.clone()) {
            return Err(InventoryError::Invalid);
        }
        let declaration: Value = serde_json::from_slice(&self.read(workflow, "workflow.json")?)?;
        let node = declaration
            .get("nodeRegistry")
            .or_else(|| declaration.get("nodes"))
            .and_then(Value::as_array)
            .and_then(|nodes| {
                nodes
                    .iter()
                    .find(|node| node.get("id").and_then(Value::as_str) == Some(node_id))
            })
            .ok_or(InventoryError::Invalid)?;
        if let Some(reference) = node.get("nodeRef") {
            let obj = reference.as_object().ok_or(InventoryError::Invalid)?;
            let nested = (
                obj.get("workflowId")
                    .and_then(Value::as_str)
                    .ok_or(InventoryError::Invalid)?
                    .into(),
                obj.get("nodeId")
                    .and_then(Value::as_str)
                    .ok_or(InventoryError::Invalid)?
                    .into(),
            );
            self.visit(&nested, stack)?;
        }
        if let Some(path) = node.get("nodeFile").and_then(Value::as_str) {
            let bytes = self.read(workflow, path)?;
            if let Ok(payload) = serde_json::from_slice::<Value>(&bytes) {
                let mut paths = BTreeSet::new();
                file_references(&payload, &mut paths);
                for path in paths {
                    self.read(workflow, &path)?;
                }
            }
        }
        stack.remove(reference);
        Ok(())
    }
}
