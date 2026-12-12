//! Database workflow snapshot reconstruction, `0700` asset staging, and bundle materialization (D39 §4.4).
#![forbid(unsafe_code)]
#![allow(dead_code)]

use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FileKind, PrivateDirOptions, Root, ensure_private_dir};
use noko_registry::bundle::{
    loader::AuthoredOverlay,
    noderef::{NodeRefError, SharedNodeSource},
    resolved::{BundleError, BundleSource, load_bundle},
};
use noko_store_sqlite::workflows::{
    AdmittedWorkflow, AssetKind, WorkflowAsset, WorkflowCatalogError, admit_workflow,
};
use noko_workflow::{
    model::{AuthoredWorkflow, NodeId, NodeKind, WorkflowDefinition},
    validate::{
        DefaultValidator, NodePayloads, ValidatedWorkflow, ValidationContext, ValidationIssue,
        validate_authored_bytes, validate_authored_toml, validate_authored_yaml,
    },
};
use ring::digest::{Context, SHA256};
use serde_json::{Map, Value};

use super::super::resolve::AdmittedDbSnapshot;

const MAX_BUNDLE_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub(crate) enum DbStageError {
    #[error("invalid workflow JSON: {0}")]
    Json(String),
    #[error("workflow materialization failed: {0}")]
    Materialize(String),
    #[error("workflow asset staging failed: {0}")]
    Asset(String),
    #[error("workflow validation failed: {0}")]
    Validation(String),
    #[error(transparent)]
    Catalog(#[from] WorkflowCatalogError),
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
}

/// Self-cleaning private `0700` execution staging root bound to a `WorkflowDefinition` lease.
struct StagedAssetLease {
    root_dir: PathBuf,
}

impl Drop for StagedAssetLease {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root_dir);
    }
}

/// Reconstructed and validated workflow ready for execution.
pub(crate) struct StagedDbWorkflow {
    pub definition: WorkflowDefinition,
    pub payloads: NodePayloads,
    pub validated: ValidatedWorkflow,
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut ctx = Context::new(&SHA256);
    ctx.update(bytes);
    let digest = ctx.finish();
    let mut out = String::with_capacity(64);
    for byte in digest.as_ref() {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn format_issues(issues: &[ValidationIssue]) -> String {
    issues
        .iter()
        .map(|i| {
            if i.path.is_empty() {
                format!("{}: {}", i.code, i.message)
            } else {
                format!("{} ({}): {}", i.code, i.path, i.message)
            }
        })
        .collect::<Vec<_>>()
        .join("; ")
}

fn validate_relative_asset_path(rel: &str) -> Result<Vec<String>, DbStageError> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.ends_with('/')
        || rel.contains("//")
        || rel.contains('\\')
        || rel.contains('\0')
    {
        return Err(DbStageError::Asset(format!(
            "invalid relative asset path: {rel}"
        )));
    }
    let mut parts = Vec::new();
    for component in Path::new(rel).components() {
        match component {
            Component::Normal(segment) => {
                let s = segment
                    .to_str()
                    .ok_or_else(|| DbStageError::Asset(format!("non-UTF-8 asset path: {rel}")))?;
                if s == "." || s == ".." {
                    return Err(DbStageError::Asset(format!(
                        "traversal component in asset path: {rel}"
                    )));
                }
                parts.push(s.to_owned());
            }
            _ => {
                return Err(DbStageError::Asset(format!(
                    "disallowed path component in asset path: {rel}"
                )));
            }
        }
    }
    if parts.is_empty() {
        return Err(DbStageError::Asset("empty asset path".into()));
    }
    Ok(parts)
}

fn ensure_staged_dir_chain(root: &Root, parts: &[String]) -> Result<(), DbStageError> {
    let mut current = root.open_dir("")?;
    for segment in parts {
        match current.stat_at(segment) {
            Ok(stat) => {
                if stat.info.kind != FileKind::Directory {
                    return Err(DbStageError::Asset(format!(
                        "staged directory component '{segment}' is not a directory"
                    )));
                }
            }
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                current.mkdir_at(segment, 0o700)?;
            }
            Err(err) => return Err(err.into()),
        }
        current = current.open_dir(segment)?;
    }
    Ok(())
}

/// Reconstruct `(WorkflowDefinition, NodePayloads)` from an admitted DB snapshot, staging any
/// `workflow_assets` into a private `0700` lease directory and validating against live host context.
pub(crate) fn reconstruct_and_stage_db_workflow(
    snapshot: &AdmittedDbSnapshot,
    staging_parent: &Path,
    validation_ctx: &ValidationContext<'_>,
) -> Result<StagedDbWorkflow, DbStageError> {
    let mut def_val: Value = serde_json::from_str(&snapshot.record.definition_json)
        .map_err(|e| DbStageError::Json(format!("definition_json: {e}")))?;
    let mut payloads_val: Value = serde_json::from_str(&snapshot.record.payloads_json)
        .map_err(|e| DbStageError::Json(format!("payloads_json: {e}")))?;

    let lease = if snapshot.assets.is_empty() {
        None
    } else {
        static STAGE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        ensure_private_dir(staging_parent, &PrivateDirOptions::default())?;
        let seq = STAGE_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let stage_dir = staging_parent.join(format!("db-stage-{}-{seq}", std::process::id()));
        ensure_private_dir(&stage_dir, &PrivateDirOptions::default())?;
        let lease = Arc::new(StagedAssetLease {
            root_dir: stage_dir.clone(),
        });
        let root = Root::open(&stage_dir, true, None)?;

        // 1. Recreate all directory assets first in parent-before-child sorted order (0700).
        let mut dirs: Vec<&WorkflowAsset> = snapshot
            .assets
            .iter()
            .filter(|a| a.kind == AssetKind::Dir)
            .collect();
        dirs.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
        for asset in dirs {
            let parts = validate_relative_asset_path(&asset.relative_path)?;
            ensure_staged_dir_chain(&root, &parts)?;
        }

        // 2. Verify SHA-256 and write all regular file assets (0700 if executable, else 0600).
        let mut files: Vec<&WorkflowAsset> = snapshot
            .assets
            .iter()
            .filter(|a| a.kind == AssetKind::File)
            .collect();
        files.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
        for asset in files {
            let parts = validate_relative_asset_path(&asset.relative_path)?;
            let bytes = asset.content.as_deref().ok_or_else(|| {
                DbStageError::Asset(format!(
                    "file asset '{}' missing content",
                    asset.relative_path
                ))
            })?;
            let expected_sha = asset.sha256.as_deref().ok_or_else(|| {
                DbStageError::Asset(format!(
                    "file asset '{}' missing sha256",
                    asset.relative_path
                ))
            })?;
            let actual_sha = sha256_hex(bytes);
            if actual_sha != expected_sha {
                return Err(DbStageError::Asset(format!(
                    "asset '{}' sha256 mismatch: expected {expected_sha}, got {actual_sha}",
                    asset.relative_path
                )));
            }
            if parts.len() > 1 {
                ensure_staged_dir_chain(&root, &parts[..parts.len() - 1])?;
            }
            let mode = if asset.is_executable { 0o700 } else { 0o600 };
            let parent_rel = if parts.len() > 1 {
                parts[..parts.len() - 1].join("/")
            } else {
                String::new()
            };
            let leaf = parts.last().expect("non-empty parts");
            let parent = if parent_rel.is_empty() {
                root.open_dir("")?
            } else {
                root.open_dir(&parent_rel)?
            };
            parent.write_atomic(leaf, bytes, mode)?;
        }

        // 3. Bind bundle-relative execution paths in definition + payloads against the pinned root.
        let canonical_stage = root.stable_path()?;
        bind_execution_paths(&mut def_val, &root, &canonical_stage)?;
        bind_execution_paths(&mut payloads_val, &root, &canonical_stage)?;
        Some(lease)
    };

    let def_bytes = serde_json::to_vec(&def_val).map_err(|e| DbStageError::Json(e.to_string()))?;
    let authored = validate_authored_bytes(&def_bytes)
        .map_err(|issues| DbStageError::Validation(format_issues(&issues)))?;
    let mut definition = WorkflowDefinition::materialize(authored)
        .map_err(|e| DbStageError::Materialize(e.to_string()))?;
    if let Some(lease) = lease {
        definition = definition.with_execution_lease(lease);
    }

    let payloads = decode_payloads(&payloads_val)?;
    let validated = DefaultValidator
        .validate_with_payloads(definition.clone(), &payloads, validation_ctx)
        .map_err(|issues| DbStageError::Validation(format_issues(&issues)))?;

    Ok(StagedDbWorkflow {
        definition,
        payloads,
        validated,
    })
}

fn decode_payloads(val: &Value) -> Result<NodePayloads, DbStageError> {
    let Some(obj) = val.as_object() else {
        return Err(DbStageError::Json(
            "payloads_json must be a JSON object".into(),
        ));
    };
    let mut payloads = NodePayloads::new();
    for (k, v) in obj {
        let id = NodeId::new(k).map_err(|e| DbStageError::Json(format!("node id '{k}': {e}")))?;
        payloads.insert(id, v.clone());
    }
    Ok(payloads)
}

fn bind_execution_paths(
    value: &mut Value,
    root: &Root,
    canonical_stage: &Path,
) -> Result<(), DbStageError> {
    match value {
        Value::Object(map) => {
            for (k, v) in map.iter_mut() {
                let expected_kind = match k.as_str() {
                    "executable" | "scriptPath" | "containerfilePath" => Some(FileKind::Regular),
                    "workingDirectory" | "contextPath" => Some(FileKind::Directory),
                    _ => None,
                };
                if let Some(kind) = expected_kind
                    && let Some(raw) = v.as_str()
                    && !raw.is_empty()
                    && !Path::new(raw).is_absolute()
                {
                    let normalized = normalize_relative_ref(raw);
                    if let Ok(parts) = validate_relative_asset_path(&normalized) {
                        let rel = parts.join("/");
                        if let Ok(stat) = root.stat_at(&rel) {
                            if stat.info.kind != kind {
                                return Err(DbStageError::Asset(format!(
                                    "asset '{rel}' for '{k}' has unexpected file kind"
                                )));
                            }
                            *v = Value::String(canonical_stage.join(&rel).display().to_string());
                            continue;
                        }
                    }
                }
                bind_execution_paths(v, root, canonical_stage)?;
            }
        }
        Value::Array(items) => {
            for item in items {
                bind_execution_paths(item, root, canonical_stage)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn normalize_relative_ref(raw: &str) -> String {
    raw.trim_start_matches("./").to_owned()
}

pub(crate) struct NoSharedNodes;

impl SharedNodeSource for NoSharedNodes {
    fn check_activation(
        &self,
        _workflow_id: &str,
    ) -> Result<(), noko_registry::bundle::noderef::NodeRefError> {
        Err(noko_registry::bundle::noderef::NodeRefError::Source(
            "shared node not found".into(),
        ))
    }

    fn load_node(
        &self,
        _workflow_id: &str,
        _node_id: &str,
    ) -> Result<Value, noko_registry::bundle::noderef::NodeRefError> {
        Err(noko_registry::bundle::noderef::NodeRefError::Source(
            "shared node not found".into(),
        ))
    }
}

/// Materialize a single workflow file (`.json`/`.yaml`/`.toml`) or bundle directory (`workflow.json`
/// + `nodeFile`/prompts/bundle-local assets) into an `AdmittedWorkflow` ready for SQLite persistence.
pub(crate) fn materialize_bundle_for_db<F>(
    path: &Path,
    parent_resolver: F,
    trusted_ctx: &ValidationContext<'_>,
) -> Result<AdmittedWorkflow, DbStageError>
where
    F: FnMut(&str) -> Result<BundleSource, noko_registry::bundle::resolved::BundleError>,
{
    let meta = std::fs::symlink_metadata(path).map_err(|e| {
        DbStageError::Materialize(format!("cannot inspect '{}': {e}", path.display()))
    })?;
    if meta.file_type().is_symlink() {
        return Err(DbStageError::Materialize(format!(
            "workflow path must not be a symlink: {}",
            path.display()
        )));
    }
    let (source, is_dir_bundle) = if meta.is_file() {
        let bytes = std::fs::read(path).map_err(|e| {
            DbStageError::Materialize(format!("cannot read '{}': {e}", path.display()))
        })?;
        if bytes.len() as u64 > MAX_BUNDLE_BYTES {
            return Err(DbStageError::Materialize(
                "workflow file exceeds 16 MiB limit".into(),
            ));
        }
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let has_extends = match ext.as_str() {
            "yaml" | "yml" | "toml" => false,
            _ => serde_json::from_slice::<Value>(&bytes)
                .ok()
                .and_then(|v| v.get("extends").filter(|e| !e.is_null()).cloned())
                .is_some(),
        };
        if has_extends {
            let mut files = BTreeMap::new();
            files.insert("workflow.json".to_owned(), bytes);
            let overlay = AuthoredOverlay::new(files)
                .map_err(|e| DbStageError::Materialize(e.to_string()))?;
            let source = BundleSource::overlay(path.to_path_buf(), overlay)
                .map_err(|e| DbStageError::Materialize(e.to_string()))?;
            (source, false)
        } else {
            let authored = match ext.as_str() {
                "yaml" | "yml" => {
                    let text = std::str::from_utf8(&bytes)
                        .map_err(|e| DbStageError::Materialize(format!("invalid UTF-8: {e}")))?;
                    validate_authored_yaml(text)
                        .map_err(|issues| DbStageError::Validation(format_issues(&issues)))?
                }
                "toml" => {
                    let text = std::str::from_utf8(&bytes)
                        .map_err(|e| DbStageError::Materialize(format!("invalid UTF-8: {e}")))?;
                    validate_authored_toml(text)
                        .map_err(|issues| DbStageError::Validation(format_issues(&issues)))?
                }
                _ => validate_authored_bytes(&bytes)
                    .map_err(|issues| DbStageError::Validation(format_issues(&issues)))?,
            };
            let raw_def =
                serde_json::to_string(&authored).map_err(|e| DbStageError::Json(e.to_string()))?;
            return Ok(admit_workflow(&raw_def, "{}", &[], trusted_ctx)?);
        }
    } else if meta.is_dir() {
        let source = BundleSource::direct(path).map_err(|e| {
            DbStageError::Materialize(format!("open bundle '{}': {e}", path.display()))
        })?;
        (source, true)
    } else {
        return Err(DbStageError::Materialize(format!(
            "workflow path is neither a file nor a directory: {}",
            path.display()
        )));
    };

    struct ParentBackedSharedNodes<'a, F>(&'a std::cell::RefCell<F>);
    impl<F> SharedNodeSource for ParentBackedSharedNodes<'_, F>
    where
        F: FnMut(&str) -> Result<BundleSource, BundleError>,
    {
        fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
            (self.0.borrow_mut())(workflow_id)
                .map(|_| ())
                .map_err(|e| NodeRefError::Source(format!("shared node not found: {e}")))
        }
        fn load_node(&self, workflow_id: &str, node_id: &str) -> Result<Value, NodeRefError> {
            let source = (self.0.borrow_mut())(workflow_id)
                .map_err(|e| NodeRefError::Source(format!("shared node not found: {e}")))?;
            let resolved = load_bundle(source, None, None, MAX_BUNDLE_BYTES, self, |parent_ref| {
                (self.0.borrow_mut())(parent_ref.as_str())
            })
            .map_err(|e| NodeRefError::Source(e.to_string()))?;
            if let Some(payload) = resolved
                .node_payloads
                .iter()
                .find_map(|(id, value)| (id.as_str() == node_id).then_some(value))
            {
                return Ok(payload.clone());
            }
            if let Some(node) = resolved
                .workflow
                .nodes
                .iter()
                .chain(&resolved.workflow.node_registry)
                .find(|node| node.id.as_str() == node_id)
            {
                return serde_json::to_value(node).map_err(|e| NodeRefError::Source(e.to_string()));
            }
            Err(NodeRefError::Source(format!(
                "shared node not found: '{node_id}' in workflow '{workflow_id}'"
            )))
        }
    }

    let parent_cell = std::cell::RefCell::new(parent_resolver);
    let shared_nodes = ParentBackedSharedNodes(&parent_cell);
    let resolved = load_bundle(
        source,
        None,
        None,
        MAX_BUNDLE_BYTES,
        &shared_nodes,
        |parent_ref| (parent_cell.borrow_mut())(parent_ref.as_str()),
    )
    .map_err(|e| DbStageError::Materialize(format!("load bundle '{}': {e}", path.display())))?;

    let (promoted_workflow, promoted_payloads) =
        promote_registry_nodes(resolved.workflow, resolved.node_payloads)?;

    let mut def_val =
        serde_json::to_value(&promoted_workflow).map_err(|e| DbStageError::Json(e.to_string()))?;
    // Preserve full authored "loop" object (including loop-readiness fields such as `required`
    // and `notifications` that AuthoredWorkflow::loop_metadata does not serialize).
    let raw_wf_path = if is_dir_bundle {
        path.join("workflow.json")
    } else {
        path.to_path_buf()
    };
    if let Ok(raw_bytes) = std::fs::read(&raw_wf_path)
        && let Ok(raw_json) = serde_json::from_slice::<Value>(&raw_bytes)
        && let Some(raw_loop) = raw_json.get("loop")
        && let Some(def_obj) = def_val.as_object_mut()
    {
        def_obj.insert("loop".into(), raw_loop.clone());
    }
    let mut payloads_map = Map::new();
    for (node_id, payload) in &promoted_payloads {
        payloads_map.insert(node_id.to_string(), payload.clone());
    }
    let mut payloads_val = Value::Object(payloads_map);

    let assets = if is_dir_bundle {
        let bundle_root = Root::open(path, true, None)?;
        let canonical_bundle = bundle_root.stable_path()?;
        relativize_bundle_paths(&mut def_val, &canonical_bundle);
        relativize_bundle_paths(&mut payloads_val, &canonical_bundle);
        capture_referenced_assets(&bundle_root, &def_val, &payloads_val)?
    } else {
        Vec::new()
    };

    let raw_def = serde_json::to_string(&def_val).map_err(|e| DbStageError::Json(e.to_string()))?;
    let raw_payloads =
        serde_json::to_string(&payloads_val).map_err(|e| DbStageError::Json(e.to_string()))?;
    Ok(admit_workflow(
        &raw_def,
        &raw_payloads,
        &assets,
        trusted_ctx,
    )?)
}

fn promote_registry_nodes(
    mut workflow: AuthoredWorkflow,
    mut payloads: NodePayloads,
) -> Result<(AuthoredWorkflow, NodePayloads), DbStageError> {
    for node in &mut workflow.nodes {
        let NodeKind::Registry(reg) = &node.kind else {
            continue;
        };
        let Some(payload) = payloads.get_mut(&node.id) else {
            continue;
        };
        let Some(payload_obj) = payload.as_object_mut() else {
            continue;
        };

        // Preserve any requiredEnvironment on the NodeKind::Registry wrapper inside payloads_json.
        if let Some(req_env) = reg
            .attributes
            .get("requiredEnvironment")
            .and_then(Value::as_array)
        {
            let mut merged: BTreeSet<String> = payload_obj
                .get("requiredEnvironment")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_owned)
                        .collect()
                })
                .unwrap_or_default();
            for item in req_env {
                if let Some(s) = item.as_str() {
                    merged.insert(s.to_owned());
                }
            }
            if !merged.is_empty() {
                payload_obj.insert(
                    "requiredEnvironment".into(),
                    Value::Array(merged.into_iter().map(Value::String).collect()),
                );
            }
        }

        // Promote NodeKind::Registry -> concrete executable NodeKind derived from payload.nodeType.
        if let Some(node_type) = payload_obj.get("nodeType").and_then(Value::as_str) {
            let mut promoted_attrs = reg.attributes.clone();
            promoted_attrs.remove("nodeFile");
            promoted_attrs.remove("nodeRef");
            let mut candidate = Map::new();
            candidate.insert("id".into(), Value::String(node.id.to_string()));
            candidate.insert("kind".into(), Value::String(node_type.to_owned()));
            for (k, v) in promoted_attrs {
                candidate.entry(k).or_insert(v);
            }
            if let Ok(promoted_kind) = serde_json::from_value::<NodeKind>(Value::Object(candidate))
            {
                node.kind = promoted_kind;
            }
        }
    }
    Ok((workflow, payloads))
}

fn capture_referenced_assets(
    bundle_root: &Root,
    def_val: &Value,
    payloads_val: &Value,
) -> Result<Vec<WorkflowAsset>, DbStageError> {
    let mut file_refs: BTreeMap<String, bool> = BTreeMap::new();
    let mut dir_refs: BTreeSet<String> = BTreeSet::new();
    collect_asset_refs(def_val, &mut file_refs, &mut dir_refs);
    collect_asset_refs(payloads_val, &mut file_refs, &mut dir_refs);

    let mut total_bytes: u64 = 0;
    let mut captured: BTreeMap<String, WorkflowAsset> = BTreeMap::new();

    for (rel, must_exec) in file_refs {
        let parts = validate_relative_asset_path(&rel)?;
        let normalized = parts.join("/");
        let stat = match bundle_root.stat_at(&normalized) {
            Ok(stat) => stat,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                continue;
            }
            Err(err) => return Err(err.into()),
        };
        if stat.info.kind != FileKind::Regular {
            return Err(DbStageError::Asset(format!(
                "referenced file asset '{normalized}' is not a regular file"
            )));
        }
        let bytes = bundle_root.read_file(&normalized, MAX_BUNDLE_BYTES)?;
        total_bytes = total_bytes.saturating_add(bytes.len() as u64);
        if total_bytes > MAX_BUNDLE_BYTES {
            return Err(DbStageError::Asset(
                "bundle assets exceed 16 MiB cap".into(),
            ));
        }
        let is_executable = must_exec || (stat.info.mode & 0o100 != 0);
        record_ancestor_dirs(&parts, &mut captured);
        captured.insert(
            normalized.clone(),
            WorkflowAsset::file(normalized, bytes, is_executable),
        );
    }

    for rel in dir_refs {
        let parts = validate_relative_asset_path(&rel)?;
        let normalized = parts.join("/");
        let stat = match bundle_root.stat_at(&normalized) {
            Ok(stat) => stat,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                continue;
            }
            Err(err) => return Err(err.into()),
        };
        if stat.info.kind != FileKind::Directory {
            return Err(DbStageError::Asset(format!(
                "referenced directory asset '{normalized}' is not a directory"
            )));
        }
        record_ancestor_dirs(&parts, &mut captured);
        captured
            .entry(normalized.clone())
            .or_insert_with(|| WorkflowAsset::dir(normalized.clone()));
        capture_dir_tree(bundle_root, &normalized, &mut total_bytes, &mut captured)?;
    }

    Ok(captured.into_values().collect())
}

fn record_ancestor_dirs(parts: &[String], captured: &mut BTreeMap<String, WorkflowAsset>) {
    for depth in 1..parts.len() {
        let prefix = parts[..depth].join("/");
        captured
            .entry(prefix.clone())
            .or_insert_with(|| WorkflowAsset::dir(prefix));
    }
}

fn capture_dir_tree(
    bundle_root: &Root,
    dir_rel: &str,
    total_bytes: &mut u64,
    captured: &mut BTreeMap<String, WorkflowAsset>,
) -> Result<(), DbStageError> {
    let dir = bundle_root.open_dir(dir_rel)?;
    let mut names = dir.names_at("")?;
    names.sort();
    for name in names {
        let child_rel = format!("{dir_rel}/{name}");
        let stat = dir.stat_at(&name)?;
        match stat.info.kind {
            FileKind::Directory => {
                captured
                    .entry(child_rel.clone())
                    .or_insert_with(|| WorkflowAsset::dir(child_rel.clone()));
                capture_dir_tree(bundle_root, &child_rel, total_bytes, captured)?;
            }
            FileKind::Regular => {
                let bytes = dir.read_file(&name, MAX_BUNDLE_BYTES)?;
                *total_bytes = total_bytes.saturating_add(bytes.len() as u64);
                if *total_bytes > MAX_BUNDLE_BYTES {
                    return Err(DbStageError::Asset(
                        "bundle assets exceed 16 MiB cap".into(),
                    ));
                }
                let is_exec = stat.info.mode & 0o100 != 0;
                captured.insert(
                    child_rel.clone(),
                    WorkflowAsset::file(child_rel, bytes, is_exec),
                );
            }
            _ => {
                return Err(DbStageError::Asset(format!(
                    "disallowed special file or symlink in asset tree: {child_rel}"
                )));
            }
        }
    }
    Ok(())
}

fn relativize_bundle_paths(value: &mut Value, bundle_root: &Path) {
    let guest_root = Path::new(noko_workflow::guest_bundle::GUEST_BUNDLE_ROOT);
    match value {
        Value::Object(map) => {
            map.remove(noko_workflow::guest_bundle::GUEST_BUNDLE_KEY);
            for (k, v) in map.iter_mut() {
                if matches!(
                    k.as_str(),
                    "executable"
                        | "scriptPath"
                        | "containerfilePath"
                        | "workingDirectory"
                        | "contextPath"
                ) && let Some(raw) = v.as_str()
                    && Path::new(raw).is_absolute()
                    && let Some(rel) = Path::new(raw)
                        .strip_prefix(bundle_root)
                        .ok()
                        .or_else(|| Path::new(raw).strip_prefix(guest_root).ok())
                {
                    let rel_str = rel
                        .components()
                        .map(|c| c.as_os_str().to_string_lossy().into_owned())
                        .collect::<Vec<_>>()
                        .join("/");
                    if !rel_str.is_empty() {
                        *v = Value::String(rel_str);
                        continue;
                    }
                }
                relativize_bundle_paths(v, bundle_root);
            }
        }
        Value::Array(items) => {
            for item in items {
                relativize_bundle_paths(item, bundle_root);
            }
        }
        _ => {}
    }
}

fn collect_asset_refs(
    value: &Value,
    file_refs: &mut BTreeMap<String, bool>,
    dir_refs: &mut BTreeSet<String>,
) {
    match value {
        Value::Object(map) => {
            for (k, v) in map {
                if let Some(raw) = v.as_str()
                    && !raw.is_empty()
                    && !Path::new(raw).is_absolute()
                {
                    let rel = normalize_relative_ref(raw);
                    match k.as_str() {
                        "executable" => {
                            if let Some((parent, _)) = rel.rsplit_once('/')
                                && !parent.is_empty()
                            {
                                dir_refs.insert(parent.to_owned());
                            }
                            file_refs.insert(rel, true);
                            continue;
                        }
                        "scriptPath" | "containerfilePath" => {
                            if k == "scriptPath"
                                && let Some((parent, _)) = rel.rsplit_once('/')
                                && !parent.is_empty()
                            {
                                dir_refs.insert(parent.to_owned());
                            }
                            file_refs.entry(rel).or_insert(false);
                            continue;
                        }
                        "workingDirectory" | "contextPath" => {
                            dir_refs.insert(rel);
                            continue;
                        }
                        _ => {}
                    }
                }
                collect_asset_refs(v, file_refs, dir_refs);
            }
        }
        Value::Array(items) => {
            for item in items {
                collect_asset_refs(item, file_refs, dir_refs);
            }
        }
        _ => {}
    }
}

/// Build an [`AuthoredOverlay`] [`BundleSource`] from a stored SQLite workflow record, including
/// `workflow.json`, any `nodeFile` payloads materialized in `payloads_json`, and all regular file
/// assets so derived child workflows inherit parent `nodeFile` references cleanly.
pub(crate) fn bundle_source_from_db_record(
    id: &str,
    definition_json: &str,
    payloads_json: &str,
    assets: &[WorkflowAsset],
) -> Result<BundleSource, BundleError> {
    let parent_err = |msg: String| BundleError::Shared(NodeRefError::Source(msg));
    let mut files: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    files.insert("workflow.json".into(), definition_json.as_bytes().to_vec());
    if let (Ok(def_val), Ok(payloads_val)) = (
        serde_json::from_str::<Value>(definition_json),
        serde_json::from_str::<Value>(payloads_json),
    ) && let Some(payloads_obj) = payloads_val.as_object()
    {
        for key in ["nodes", "nodeRegistry"] {
            if let Some(items) = def_val.get(key).and_then(Value::as_array) {
                for item in items {
                    let Some(id_str) = item.get("id").and_then(Value::as_str) else {
                        continue;
                    };
                    let Some(file) = item.get("nodeFile").and_then(Value::as_str) else {
                        continue;
                    };
                    if let Some(payload) = payloads_obj.get(id_str)
                        && let Ok(bytes) = serde_json::to_vec(payload)
                    {
                        files.insert(file.to_owned(), bytes);
                    }
                }
            }
        }
    }
    for asset in assets {
        if asset.kind == AssetKind::File
            && let Some(bytes) = asset.content.as_deref()
        {
            files.insert(asset.relative_path.clone(), bytes.to_vec());
        }
    }
    let overlay = AuthoredOverlay::new(files).map_err(|e| parent_err(e.to_string()))?;
    BundleSource::overlay(PathBuf::from(format!("/db-workflow/{id}")), overlay)
        .map_err(|e| parent_err(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{WorkflowRecord, WorkflowSourceKind};
    use noko_workflow::validate::PluginCatalog;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn reconstruct_stages_empty_dir_and_executable_file_after_source_removed() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let stage_parent = root.join("staging");

        let script_bytes = b"#!/bin/sh\necho ok\n".to_vec();
        let assets = vec![
            WorkflowAsset::dir("image"),
            WorkflowAsset::dir("scripts"),
            WorkflowAsset::file("scripts/run.sh", script_bytes, true),
        ];

        let def_json = serde_json::json!({
            "id": "staged-demo",
            "nodes": [
                {
                    "id": "step1",
                    "kind": "command"
                }
            ],
            "steps": [
                { "id": "s1", "nodeId": "step1" }
            ]
        })
        .to_string();
        let payloads_json = serde_json::json!({
            "step1": {
                "nodeType": "command",
                "command": {
                    "executable": "scripts/run.sh"
                },
                "workingDirectory": "image"
            }
        })
        .to_string();

        let snapshot = AdmittedDbSnapshot {
            record: WorkflowRecord {
                id: "staged-demo".into(),
                definition_json: def_json,
                payloads_json,
                digest: "0".repeat(64),
                source_kind: WorkflowSourceKind::User,
                source_scope: None,
                source_store_root: None,
                source_package: None,
                source_package_version: None,
                active: true,
                revision: 1,
                created_at: "2026-01-01T00:00:00Z".into(),
                updated_at: "2026-01-01T00:00:00Z".into(),
            },
            assets,
            from_ephemeral: false,
        };

        let catalog = PluginCatalog::default();
        let ctx = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let staged = reconstruct_and_stage_db_workflow(&snapshot, &stage_parent, &ctx).unwrap();
        assert_eq!(staged.definition.authored().id.as_str(), "staged-demo");

        // Verify empty dir and 0700 executable were staged under the private lease dir.
        let stage_entries: Vec<_> = std::fs::read_dir(&stage_parent)
            .unwrap()
            .filter_map(Result::ok)
            .map(|e| e.path())
            .collect();
        assert_eq!(stage_entries.len(), 1);
        let lease_dir = &stage_entries[0];
        assert!(lease_dir.join("image").is_dir());
        let mode = std::fs::metadata(lease_dir.join("scripts/run.sh"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o700);

        // Dropping the definition cleans up the staging directory automatically.
        drop(staged);
        assert!(!lease_dir.exists());
    }
}
