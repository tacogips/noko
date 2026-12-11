//! Canonical version 1 documents bound to the bundle loader's authored reads.
use crate::{
    IntegrityStatus, PackageKind, PackageManifestView,
    bundle::{
        loader::AuthoredOverlay,
        resolved::{AuthoredCapture, ResolvedBundle},
    },
};
use noko_workflow::{
    inherit::riela::{Declaration, is_derived},
    model::{AuthoredWorkflow, NodeKind},
    validate::NodePayloads,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, fmt::Write, path::Path};

/// The materialized runtime in a durable definition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Runtime {
    pub workflow: AuthoredWorkflow,
    pub node_payloads: NodePayloads,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package_manifest: Option<Value>,
}

/// A stored definition and the verbatim local authored JSON and prompt texts.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Document {
    pub format_version: u32,
    pub runtime: Runtime,
    pub authored_files: BTreeMap<String, String>,
}

/// A definition cannot be encoded, captured or reconstructed faithfully.
#[derive(Debug, thiserror::Error)]
pub enum DocumentError {
    #[error("invalid version 1 definition")]
    Invalid,
    #[error("bundle was loaded without definition capture")]
    CaptureUnavailable,
    #[error("invalid authored path: {0}")]
    InvalidPath(String),
    #[error("authored overlay file set does not match the workflow references")]
    IncompleteOverlay,
    #[error("a derived workflow's prompts are edited in its parent")]
    DerivedPrompt,
    #[error("invalid authored UTF-8: {0}")]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("invalid definition JSON: {0}")]
    Json(#[from] serde_json::Error),
}

pub(crate) fn valid_path(path: &str) -> bool {
    noko_fsafe::valid_rel(path)
        && !path.contains('\\')
        && !matches!(path.as_bytes(), [letter, b':', b'/', ..] if letter.is_ascii_alphabetic())
}

impl Document {
    /// Capture runtime and source text from the same pinned or overlay loads.
    pub fn from_bundle(bundle: &ResolvedBundle) -> Result<Self, DocumentError> {
        let capture = bundle
            .authored_capture
            .as_ref()
            .ok_or(DocumentError::CaptureUnavailable)?;
        if capture
            .overlay_paths
            .as_ref()
            .is_some_and(|paths| !paths.iter().eq(capture.files.keys()))
        {
            return Err(DocumentError::IncompleteOverlay);
        }
        let authored_files = capture
            .files
            .iter()
            .map(|(path, bytes)| Ok((path.clone(), String::from_utf8(bytes.clone())?)))
            .collect::<Result<_, DocumentError>>()?;
        let mut workflow = serde_json::to_value(&bundle.workflow)?;
        let mut payloads = serde_json::to_value(&bundle.node_payloads)?;
        portable_execution_paths(&mut workflow, capture);
        portable_execution_paths(&mut payloads, capture);
        let document = Self {
            format_version: 1,
            runtime: Runtime {
                workflow: serde_json::from_value(workflow)?,
                node_payloads: serde_json::from_value(payloads)?,
                package_manifest: bundle
                    .package_manifest
                    .as_ref()
                    .map(package_view)
                    .transpose()?,
            },
            authored_files,
        };
        document.validate()?;
        Ok(document)
    }

    /// Decode and validate a version 1 definition.
    pub fn decode(bytes: &[u8]) -> Result<Self, DocumentError> {
        let document: Self = serde_json::from_slice(bytes)?;
        document.validate()?;
        Ok(document)
    }

    pub(crate) fn validate(&self) -> Result<(), DocumentError> {
        if self.format_version != 1 {
            return Err(DocumentError::Invalid);
        }
        let source = self
            .authored_files
            .get("workflow.json")
            .ok_or(DocumentError::Invalid)?;
        // A derived declaration is not itself a workflow; its runtime is.
        let id = match Declaration::parse(source.as_bytes()).map_err(|_| DocumentError::Invalid)? {
            // As Riela, a derived definition authors only its declaration.
            Some(declaration) if self.authored_files.len() == 1 => declaration.workflow_id,
            Some(_) => return Err(DocumentError::Invalid),
            None => {
                noko_workflow::validate::validate_authored_bytes(source.as_bytes())
                    .map_err(|_| DocumentError::Invalid)?
                    .id
            }
        };
        if id != self.runtime.workflow.id
            || noko_workflow::validate::validate_authored_typed(&self.runtime.workflow).is_err()
            || self
                .runtime
                .node_payloads
                .values()
                .any(|payload| !payload.is_object())
            || self
                .runtime
                .package_manifest
                .as_ref()
                .is_some_and(|manifest| !manifest.is_object())
        {
            return Err(DocumentError::Invalid);
        }
        self.authored_view()?;
        Ok(())
    }

    /// Compact JSON with deterministic key ordering.
    pub fn canonical_bytes(&self) -> Result<Vec<u8>, DocumentError> {
        self.validate()?;
        let mut value = serde_json::to_value(self)?;
        value.sort_all_objects();
        Ok(serde_json::to_vec(&value)?)
    }

    /// SHA-256 of the canonical document.
    pub fn digest(&self) -> Result<String, DocumentError> {
        let digest = ring::digest::digest(&ring::digest::SHA256, &self.canonical_bytes()?);
        let mut encoded = String::with_capacity(64);
        for byte in digest.as_ref() {
            let _ = write!(encoded, "{byte:02x}");
        }
        Ok(encoded)
    }

    /// Structured JSON for authored JSON files, and unchanged strings for text files.
    pub fn authored_view(&self) -> Result<Value, DocumentError> {
        let mut files = serde_json::Map::new();
        for (path, text) in &self.authored_files {
            if !valid_path(path) {
                return Err(DocumentError::InvalidPath(path.clone()));
            }
            let value = if path.ends_with(".json") {
                serde_json::from_str(text)?
            } else {
                Value::String(text.clone())
            };
            files.insert(path.clone(), value);
        }
        Ok(Value::Object(files))
    }

    /// Preserve unchanged authored JSON verbatim and pretty-print only modified JSON.
    pub fn files_from_view(
        view: &Value,
        previous: &BTreeMap<String, String>,
    ) -> Result<BTreeMap<String, String>, DocumentError> {
        let files = view.as_object().ok_or(DocumentError::Invalid)?;
        files
            .iter()
            .map(|(path, value)| {
                if !valid_path(path) {
                    return Err(DocumentError::InvalidPath(path.clone()));
                }
                let text = if path.ends_with(".json") {
                    if let Some(previous) = previous.get(path)
                        && serde_json::from_str::<Value>(previous)
                            .as_ref()
                            .is_ok_and(|old| old == value)
                    {
                        previous.clone()
                    } else {
                        let mut value = value.clone();
                        value.sort_all_objects();
                        let mut text = serde_json::to_string_pretty(&value)?;
                        text.push('\n');
                        text
                    }
                } else {
                    value.as_str().ok_or(DocumentError::Invalid)?.to_owned()
                };
                Ok((path.clone(), text))
            })
            .collect()
    }

    /// Whether the authored workflow uses object-form `extends`.
    #[must_use]
    pub fn is_derived(&self) -> bool {
        self.authored_files
            .get("workflow.json")
            .is_some_and(|source| is_derived(source.as_bytes()))
    }

    pub(crate) fn prompt_update(
        &self,
        node_id: Option<&str>,
        prompt: &str,
    ) -> Result<BTreeMap<String, String>, DocumentError> {
        if self.is_derived() {
            return Err(DocumentError::DerivedPrompt);
        }
        let workflow: AuthoredWorkflow = serde_json::from_str(
            self.authored_files
                .get("workflow.json")
                .ok_or(DocumentError::Invalid)?,
        )?;
        let nodes: BTreeMap<_, _> = workflow
            .nodes
            .iter()
            .chain(&workflow.node_registry)
            .filter_map(|node| match &node.kind {
                NodeKind::Registry(reference) if reference.node_ref.is_none() => reference
                    .node_file
                    .as_deref()
                    .map(|file| (node.id.as_str(), file)),
                _ => None,
            })
            .collect();
        let node_file = match node_id {
            Some(id) => nodes.get(id).copied(),
            None if nodes.len() == 1 => nodes.values().next().copied(),
            None => None,
        }
        .ok_or(DocumentError::Invalid)?;
        let mut files = self.authored_files.clone();
        let original = files.get(node_file).ok_or(DocumentError::Invalid)?;
        let mut node: Value = serde_json::from_str(original)?;
        let fields = node.as_object_mut().ok_or(DocumentError::Invalid)?;
        if fields.contains_key("nodeRef") {
            return Err(DocumentError::Invalid);
        }
        if let Some(path) = fields.get("promptTemplateFile") {
            let path = path.as_str().ok_or(DocumentError::Invalid)?;
            *files.get_mut(path).ok_or(DocumentError::Invalid)? = prompt.to_owned();
        } else {
            fields.insert("promptTemplate".into(), Value::String(prompt.to_owned()));
            if serde_json::from_str::<Value>(original)? != node {
                node.sort_all_objects();
                let mut text = serde_json::to_string_pretty(&node)?;
                text.push('\n');
                files.insert(node_file.to_owned(), text);
            }
        }
        Ok(files)
    }

    /// Build an exclusive authored overlay with no disk fallback.
    pub fn overlay(files: BTreeMap<String, String>) -> Result<AuthoredOverlay, DocumentError> {
        if let Some(path) = files.keys().find(|path| !valid_path(path)) {
            return Err(DocumentError::InvalidPath(path.clone()));
        }
        AuthoredOverlay::new(
            files
                .into_iter()
                .map(|(path, text)| (path, text.into_bytes()))
                .collect(),
        )
        .map_err(|_| DocumentError::Invalid)
    }
}

fn portable_execution_paths(value: &mut Value, capture: &AuthoredCapture) {
    match value {
        Value::Object(object) => {
            for (key, child) in object {
                if matches!(
                    key.as_str(),
                    "executable"
                        | "scriptPath"
                        | "workingDirectory"
                        | "containerfilePath"
                        | "contextPath"
                ) && let Some(text) = child.as_str()
                {
                    let absolute = Path::new(text);
                    let relative = capture
                        .directories
                        .iter()
                        .filter_map(|root| absolute.strip_prefix(root).ok())
                        .min_by_key(|path| path.components().count())
                        .or_else(|| {
                            let relative = absolute
                                .strip_prefix(capture.detached_root.as_ref()?)
                                .ok()?;
                            let prefix = relative.components().next()?;
                            relative.strip_prefix(Path::new(&prefix)).ok()
                        });
                    if let Some(relative) =
                        relative.and_then(Path::to_str).filter(|v| !v.is_empty())
                    {
                        *child = Value::String(relative.to_owned());
                    }
                } else {
                    portable_execution_paths(child, capture);
                }
            }
        }
        Value::Array(array) => {
            for child in array {
                portable_execution_paths(child, capture);
            }
        }
        _ => (),
    }
}

fn package_view(package: &PackageManifestView) -> Result<Value, DocumentError> {
    let workflows = package
        .workflows
        .iter()
        .map(|workflow| {
            let path = workflow.path.to_str().ok_or(DocumentError::Invalid)?;
            Ok(json!({"id": workflow.id, "path": path}))
        })
        .collect::<Result<Vec<_>, DocumentError>>()?;
    let actions = package
        .plugin_actions
        .iter()
        .map(|action| {
            let executable = action
                .pinned_executable
                .to_str()
                .ok_or(DocumentError::Invalid)?;
            Ok(json!({
                "pluginId": action.plugin_id,
                "actionName": action.action_name,
                "workflowIds": action.workflow_ids,
                "pinnedExecutable": executable,
                "hostScopes": action.host_scopes,
            }))
        })
        .collect::<Result<Vec<_>, DocumentError>>()?;
    Ok(json!({
        "name": package.name,
        "version": package.version,
        "kind": match package.kind {
            PackageKind::Workflow => "workflow",
            PackageKind::Plugin => "plugin",
            PackageKind::Combined => "combined",
        },
        "workflows": workflows,
        "integrity": match package.integrity {
            IntegrityStatus::Verified => "verified",
            IntegrityStatus::Mismatch => "mismatch",
            IntegrityStatus::Unverified => "unverified",
        },
        "pluginActions": actions,
    }))
}
