//! Materialized workflow bundles from pinned, contained sources.
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FileKind, Root};
use noko_workflow::{
    inherit::resolve_extends,
    model::{AuthoredWorkflow, NodeId, NodeKind, PromptVariant, WorkflowId},
    validate::NodePayloads,
};
use serde_json::Value;
use thiserror::Error;

use super::{
    extends::ResolveError,
    loader::{AuthoredOverlay, BundleReader, LoadError},
    noderef::{NodeRefError, SharedNodeSource, resolve_node},
};
use crate::PackageManifestView;

/// A workflow source opened beneath a pinned registry scope, or an exclusive overlay.
pub struct BundleSource {
    reader: BundleReader,
    directory: PathBuf,
    capture_authored: bool,
}

impl BundleSource {
    /// Open a no-follow workflow directory relative to the pinned scope.
    pub fn scoped(scope: &Path, relative: &str) -> Result<Self, LoadError> {
        let root = Root::open(scope, true, None)?;
        Self::pinned(&root, relative)
    }

    /// Open a workflow beneath an already pinned scope without reopening its path.
    pub fn pinned(root: &Root, relative: &str) -> Result<Self, LoadError> {
        if relative.is_empty()
            || !Path::new(relative)
                .components()
                .all(|c| matches!(c, Component::Normal(_)))
        {
            return Err(LoadError::InvalidPath);
        }
        let directory = root.open_dir(relative)?;
        let path = directory.stable_path()?;
        Ok(Self {
            reader: BundleReader::Disk(directory),
            directory: path,
            capture_authored: false,
        })
    }
    pub(crate) fn opened(root: Root) -> Result<Self, LoadError> {
        let directory = root.stable_path()?;
        Ok(Self {
            reader: BundleReader::Disk(root),
            directory,
            capture_authored: false,
        })
    }
    /// Open an explicitly selected direct workflow directory.
    pub fn direct(directory: &Path) -> Result<Self, LoadError> {
        let root = Root::open(directory, true, None)?;
        let path = root.stable_path()?;
        Ok(Self {
            reader: BundleReader::Disk(root),
            directory: path,
            capture_authored: false,
        })
    }
    /// Use a complete in-memory overlay with an absolute identity for cycle checks.
    pub fn overlay(directory: PathBuf, overlay: AuthoredOverlay) -> Result<Self, LoadError> {
        if !directory.is_absolute()
            || directory
                .components()
                .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return Err(LoadError::InvalidPath);
        }
        Ok(Self {
            reader: BundleReader::Overlay(overlay),
            directory,
            capture_authored: false,
        })
    }
    /// Retain the exact local authored text read during definition resolution.
    pub fn with_definition_capture(mut self) -> Self {
        self.capture_authored = true;
        self
    }
}

/// Resolved authored workflow and external payloads, with registry-owned package data.
#[derive(Debug)]
pub struct ResolvedBundle {
    pub workflow: AuthoredWorkflow,
    pub node_payloads: NodePayloads,
    pub package_manifest: Option<PackageManifestView>,
    pub configured_workflow_directory: PathBuf,
    /// Detached execution assets retained for mutable workflows.
    pub pinned_execution: Option<Arc<crate::mutable::PinnedExecutionRoot>>,
    /// Source identity captured under the catalog lock for mutable workflows.
    pub source_pin: Option<noko_workflow::model::WorkflowSourcePin>,
    pub(crate) authored_capture: Option<Box<AuthoredCapture>>,
}

#[derive(Debug)]
pub(crate) struct AuthoredCapture {
    pub(crate) files: BTreeMap<String, Vec<u8>>,
    pub(crate) overlay_paths: Option<Vec<String>>,
    pub(crate) directories: Vec<PathBuf>,
    pub(crate) detached_root: Option<PathBuf>,
}

/// Bundle loading or materialization failure.
#[derive(Debug, Error)]
pub enum BundleError {
    #[error(transparent)]
    Load(#[from] LoadError),
    #[error(transparent)]
    Resolve(#[from] ResolveError),
    #[error(transparent)]
    Shared(#[from] NodeRefError),
    #[error("invalid asset JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("prompt asset is not UTF-8")]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("invalid node payload")]
    InvalidPayload,
}

fn hydrate_variant(
    variant: &mut PromptVariant,
    read: &mut impl FnMut(&str) -> Result<Vec<u8>, LoadError>,
) -> Result<(), BundleError> {
    for (text, file) in [
        (
            &mut variant.system_prompt_template,
            &variant.system_prompt_template_file,
        ),
        (&mut variant.prompt_template, &variant.prompt_template_file),
        (
            &mut variant.session_start_prompt_template,
            &variant.session_start_prompt_template_file,
        ),
    ] {
        if let Some(path) = file {
            *text = Some(String::from_utf8(read(path)?)?);
        }
    }
    variant.system_prompt_template_file = None;
    variant.prompt_template_file = None;
    variant.session_start_prompt_template_file = None;
    Ok(())
}

fn hydrate(
    payload: &mut Value,
    read: &mut impl FnMut(&str) -> Result<Vec<u8>, LoadError>,
) -> Result<(), BundleError> {
    let object = payload.as_object_mut().ok_or(BundleError::InvalidPayload)?;
    for (file, text) in [
        ("systemPromptTemplateFile", "systemPromptTemplate"),
        ("promptTemplateFile", "promptTemplate"),
        (
            "sessionStartPromptTemplateFile",
            "sessionStartPromptTemplate",
        ),
    ] {
        if let Some(path) = object.remove(file) {
            let path = path.as_str().ok_or(BundleError::InvalidPayload)?;
            let value = String::from_utf8(read(path)?)?;
            object.insert(text.into(), Value::String(value));
        }
    }
    if let Some(variants) = object.get_mut("promptVariants") {
        let mut typed: BTreeMap<String, PromptVariant> = serde_json::from_value(variants.clone())?;
        for variant in typed.values_mut() {
            hydrate_variant(variant, read)?;
        }
        *variants = serde_json::to_value(typed)?;
    }
    Ok(())
}

fn has_execution_path(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.iter().any(|(key, value)| {
            matches!(
                key.as_str(),
                "executable"
                    | "scriptPath"
                    | "workingDirectory"
                    | "containerfilePath"
                    | "contextPath"
            ) || has_execution_path(value)
        }),
        Value::Array(values) => values.iter().any(has_execution_path),
        _ => false,
    }
}

fn has_executable(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.iter().any(|(key, value)| {
            matches!(key.as_str(), "executable" | "scriptPath") || has_executable(value)
        }),
        Value::Array(values) => values.iter().any(has_executable),
        _ => false,
    }
}

// Bind paths while the original inheritance layer is still known. The detached
// root is private and sealed; reopening its path checks that it still names the
// descriptor before exposing a path to an execution consumer.
fn bind_execution(value: &mut Value, source: &BundleSource) -> Result<(), BundleError> {
    let BundleReader::Disk(root) = &source.reader else {
        return Err(BundleError::InvalidPayload);
    };
    let path = root.stable_path().map_err(LoadError::from)?;
    let reopened = Root::open(&path, true, None).map_err(LoadError::from)?;
    if root.identity() != reopened.identity() {
        return Err(BundleError::InvalidPayload);
    }
    fn visit(value: &mut Value, root: &Root, base: &Path) -> Result<(), BundleError> {
        match value {
            Value::Object(map) => {
                for (key, child) in map {
                    let kind = match key.as_str() {
                        "executable" | "scriptPath" => Some((FileKind::Regular, true)),
                        "containerfilePath" => Some((FileKind::Regular, false)),
                        "workingDirectory" | "contextPath" => Some((FileKind::Directory, false)),
                        _ => None,
                    };
                    if let Some((expected, executable)) = kind {
                        let raw = child.as_str().ok_or(BundleError::InvalidPayload)?;
                        let relative = raw.strip_prefix("./").unwrap_or(raw);
                        if relative.is_empty()
                            || !Path::new(relative)
                                .components()
                                .all(|c| matches!(c, Component::Normal(_)))
                        {
                            return Err(BundleError::InvalidPayload);
                        }
                        let info = root.stat_at(relative).map_err(LoadError::from)?.info;
                        if info.kind != expected
                            || info.uid != noko_fsafe::current_euid()
                            || (executable && info.mode & 0o100 == 0)
                        {
                            return Err(BundleError::InvalidPayload);
                        }
                        *child = Value::String(
                            base.join(relative)
                                .to_str()
                                .ok_or(BundleError::InvalidPayload)?
                                .to_owned(),
                        );
                    } else {
                        visit(child, root, base)?;
                    }
                }
            }
            Value::Array(items) => {
                for item in items {
                    visit(item, root, base)?;
                }
            }
            _ => {}
        }
        Ok(())
    }
    visit(value, root, &path)
}

/// Materialize one authored layer before it is merged with a different origin.
///
/// The caller must supply the verified origin that declared the payload.
/// For a shared reference, check the origin's activation and integrity before
/// resolving its source, and retain the pinned execution snapshot while using
/// any bound execution paths.
pub fn materialize_payload(
    payload: &mut Value,
    source: &BundleSource,
    limit: u64,
) -> Result<(), BundleError> {
    materialize_with(payload, source, &mut |path| source.reader.read(path, limit))
}

fn materialize_with(
    payload: &mut Value,
    source: &BundleSource,
    read: &mut impl FnMut(&str) -> Result<Vec<u8>, LoadError>,
) -> Result<(), BundleError> {
    if payload.get("nodeRef").is_some() && payload.get("nodeFile").is_some() {
        return Err(BundleError::InvalidPayload);
    }
    hydrate(payload, read)?;
    if has_execution_path(payload) {
        bind_execution(payload, source)?;
    }
    Ok(())
}

/// Resolve inheritance and read every winning external node from its own source layer.
/// The shared source must check live activation before opening its detached payload.
pub fn load_bundle(
    root: BundleSource,
    expected_id: Option<&WorkflowId>,
    package_manifest: Option<PackageManifestView>,
    max_bytes: u64,
    shared: &impl SharedNodeSource,
    parent: impl FnMut(&WorkflowId) -> Result<BundleSource, BundleError>,
) -> Result<ResolvedBundle, BundleError> {
    load_bundle_inner(
        root,
        expected_id,
        package_manifest,
        max_bytes,
        shared,
        parent,
        false,
    )
}

pub(crate) fn load_pinned_bundle(
    root: BundleSource,
    expected_id: Option<&WorkflowId>,
    max_bytes: u64,
    shared: &impl SharedNodeSource,
    parent: impl FnMut(&WorkflowId) -> Result<BundleSource, BundleError>,
) -> Result<ResolvedBundle, BundleError> {
    load_bundle_inner(root, expected_id, None, max_bytes, shared, parent, true)
}

fn load_bundle_inner(
    root: BundleSource,
    expected_id: Option<&WorkflowId>,
    package_manifest: Option<PackageManifestView>,
    max_bytes: u64,
    shared: &impl SharedNodeSource,
    mut parent: impl FnMut(&WorkflowId) -> Result<BundleSource, BundleError>,
    pinned: bool,
) -> Result<ResolvedBundle, BundleError> {
    let configured_workflow_directory = root.directory.clone();
    let mut authored_capture = root.capture_authored.then(|| {
        Box::new(AuthoredCapture {
            files: BTreeMap::new(),
            overlay_paths: root.reader.overlay_paths(),
            directories: Vec::new(),
            detached_root: if pinned {
                root.directory.parent().map(Path::to_path_buf)
            } else {
                None
            },
        })
    });
    let mut layers = Vec::new();
    let mut definitions = BTreeMap::new();
    let mut markers = BTreeSet::new();
    let mut current = root;
    let mut expected = expected_id.cloned();
    let mut root_id = None;
    loop {
        let bytes = current.reader.read("workflow.json", max_bytes)?;
        let mut workflow: AuthoredWorkflow =
            serde_json::from_slice(&bytes).map_err(LoadError::from)?;
        if layers.is_empty()
            && let Some(capture) = &mut authored_capture
        {
            capture.files.insert("workflow.json".into(), bytes);
        }
        {
            for node in workflow.nodes.iter_mut().chain(&mut workflow.node_registry) {
                if matches!(node.kind, NodeKind::Command(_) | NodeKind::Container(_)) {
                    let mut value = serde_json::to_value(&node.kind)?;
                    if matches!(node.kind, NodeKind::Command(_)) && !has_executable(&value) {
                        return Err(BundleError::InvalidPayload);
                    }
                    if has_execution_path(&value) {
                        bind_execution(&mut value, &current)?;
                    }
                    node.kind = serde_json::from_value(value)?;
                }
            }
        }
        if expected.as_ref().is_some_and(|id| id != &workflow.id) {
            return Err(ResolveError::MismatchedId.into());
        }
        let marker = format!("{}@{}", workflow.id, current.directory.display());
        if definitions.contains_key(&workflow.id) || !markers.insert(marker.clone()) {
            return Err(ResolveError::Cycle(marker).into());
        }
        if layers.is_empty() {
            root_id = Some(workflow.id.clone());
        }
        let next = workflow.extends.clone();
        definitions.insert(workflow.id.clone(), workflow.clone());
        layers.push((current, workflow));
        match next {
            Some(id) => {
                current = parent(&id)?;
                expected = Some(id);
            }
            None => break,
        }
    }
    let root_id = root_id.ok_or(BundleError::InvalidPayload)?;
    let workflow = resolve_extends(&root_id, &definitions).map_err(ResolveError::from)?;
    let mut node_payloads = NodePayloads::new();
    let mut selected: BTreeSet<(bool, NodeId)> = BTreeSet::new();
    for (index, (source, layer)) in layers.iter().enumerate() {
        let mut read = |path: &str| -> Result<Vec<u8>, LoadError> {
            if index == 0
                && let Some(capture) = &mut authored_capture
            {
                if let Some(bytes) = capture.files.get(path) {
                    return Ok(bytes.clone());
                }
                let bytes = source.reader.read(path, max_bytes)?;
                capture.files.insert(path.to_owned(), bytes.clone());
                Ok(bytes)
            } else {
                source.reader.read(path, max_bytes)
            }
        };
        for (registry, nodes) in [(false, &layer.nodes), (true, &layer.node_registry)] {
            for node in nodes {
                if !selected.insert((registry, node.id.clone())) {
                    continue;
                }
                let NodeKind::Registry(reference) = &node.kind else {
                    continue;
                };
                if reference.node_ref.is_some() && reference.node_file.is_some() {
                    return Err(BundleError::InvalidPayload);
                }
                let mut payload = if let Some(file) = &reference.node_file {
                    serde_json::from_slice(&read(file)?)?
                } else if reference.node_ref.is_some() {
                    serde_json::to_value(reference)?
                } else {
                    continue;
                };
                materialize_with(&mut payload, source, &mut read)?;
                if payload.get("nodeRef").is_some() {
                    if payload.get("nodeFile").is_some() {
                        return Err(BundleError::InvalidPayload);
                    }
                    payload = resolve_node(shared, payload)?;
                }
                if pinned
                    && ["nodeType", "kind"]
                        .iter()
                        .any(|key| payload.get(key).and_then(Value::as_str) == Some("command"))
                    && !has_executable(&payload)
                {
                    return Err(BundleError::InvalidPayload);
                }
                node_payloads.insert(node.id.clone(), payload);
            }
        }
    }
    if let Some(capture) = &mut authored_capture {
        capture.directories = layers
            .iter()
            .map(|(source, _)| source.directory.clone())
            .collect();
    }
    Ok(ResolvedBundle {
        workflow,
        node_payloads,
        package_manifest,
        configured_workflow_directory,
        pinned_execution: None,
        source_pin: None,
        authored_capture,
    })
}
