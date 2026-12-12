//! Lossless, collision-free workflow export (`noko workflow export`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::OpenOptions,
    future::Future,
    io::Write,
    path::{Component, Path, PathBuf},
    pin::Pin,
};

use noko_cliargs::{Scanner, Token};
use noko_fsafe::{FileKind, PrivateDirOptions, Root, ensure_private_dir};
use noko_store_sqlite::workflows::{AssetKind, PackageScope, WorkflowAsset, admission::sha256_hex};
use noko_workflow::{
    model::{AuthoredWorkflow, NodeKind, RegistryNode},
    validate::validate_authored_bytes,
};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition, execution::resolve::AdmittedDbSnapshot, session_store::LocalSessionStore,
    },
};

use super::db_helpers::{
    check_removed_flag, format_issues, load_visible_db_snapshot, parse_package_scope,
    resolve_input_path,
};

struct Export {
    id: String,
    file: Option<PathBuf>,
    dir: Option<PathBuf>,
    compact: bool,
    scope: Option<PackageScope>,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut id = None;
    let mut file = None;
    let mut dir = None;
    let mut compact = false;
    let mut scope = None;
    let mut output = "text".to_owned();

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) if id.is_none() => id = Some(value),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "compact" {
                    compact = true;
                    continue;
                }
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "file" => file = Some(PathBuf::from(value)),
                    "dir" => dir = Some(PathBuf::from(value)),
                    "scope" => scope = parse_package_scope(&value)?,
                    "output" if matches!(value.as_str(), "text" | "json") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow export arguments".into())),
        }
    }

    if file.is_some() && dir.is_some() {
        return Err(UsageError("--file and --dir cannot be combined".into()));
    }

    Ok(Box::new(Export {
        id: id.ok_or_else(|| UsageError("missing workflow id".into()))?,
        file,
        dir,
        compact,
        scope,
        output,
    }))
}

/// Deterministic D39 §5.1 top-level payload directory allocator.
fn allocate_payload_root(occupied_roots: &BTreeSet<String>) -> String {
    if !occupied_roots.contains("nodes") {
        return "nodes".to_owned();
    }
    if !occupied_roots.contains(".noko-exported-payloads") {
        return ".noko-exported-payloads".to_owned();
    }
    let mut k: usize = 1;
    loop {
        let candidate = format!(".noko-exported-payloads-{k}");
        if !occupied_roots.contains(&candidate) {
            return candidate;
        }
        k += 1;
    }
}

/// Allocate a case-insensitive collision-free filename `<nodeId>.json` (or `<nodeId>-k.json`).
fn allocate_payload_filename(node_id: &str, used_lower: &mut BTreeSet<String>) -> String {
    let base = format!("{node_id}.json");
    if used_lower.insert(base.to_ascii_lowercase()) {
        return base;
    }
    let mut k: usize = 1;
    loop {
        let candidate = format!("{node_id}-{k}.json");
        if used_lower.insert(candidate.to_ascii_lowercase()) {
            return candidate;
        }
        k += 1;
    }
}

fn concrete_node_type(kind: &NodeKind) -> Option<&'static str> {
    match kind {
        NodeKind::Agent(_) => Some("agent"),
        NodeKind::Command(_) => Some("command"),
        NodeKind::Container(_) => Some("container"),
        NodeKind::Plugin(_) => Some("plugin"),
        NodeKind::Projection(_) => Some("projection"),
        NodeKind::Sleep(_) => Some("sleep"),
        NodeKind::Registry(_) => None,
    }
}

fn extract_node_required_env(kind: &NodeKind) -> Vec<String> {
    let attrs = match kind {
        NodeKind::Agent(n) => Some(&n.attributes),
        NodeKind::Command(n) => Some(&n.attributes),
        NodeKind::Container(n) => Some(&n.attributes),
        NodeKind::Plugin(n) => Some(&n.attributes),
        NodeKind::Projection(n) => Some(&n.attributes),
        NodeKind::Sleep(n) => Some(&n.attributes),
        NodeKind::Registry(r) => return r.required_environment.clone(),
    };
    attrs
        .and_then(|m| m.get("requiredEnvironment"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

fn write_exclusive_file(path: &Path, bytes: &[u8], mode: u32) -> Result<(), String> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(mode);
    }
    let mut file = opts
        .open(path)
        .map_err(|e| format!("failed creating '{}': {e}", path.display()))?;
    file.write_all(bytes)
        .map_err(|e| format!("failed writing '{}': {e}", path.display()))?;
    Ok(())
}

fn validate_asset_rel_parts(rel: &str) -> Result<Vec<String>, String> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.ends_with('/')
        || rel.contains("//")
        || rel.contains('\\')
        || rel.contains('\0')
    {
        return Err(format!("invalid asset relative path: {rel}"));
    }
    let mut parts = Vec::new();
    for c in Path::new(rel).components() {
        match c {
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| format!("non-UTF-8 asset path: {rel}"))?;
                if s == "." || s == ".." {
                    return Err(format!("traversal component in asset path: {rel}"));
                }
                parts.push(s.to_owned());
            }
            _ => return Err(format!("invalid component in asset path: {rel}")),
        }
    }
    if parts.is_empty() {
        return Err("empty asset path".into());
    }
    Ok(parts)
}

fn ensure_dir_chain(root: &Root, parts: &[String]) -> Result<(), String> {
    let mut current = root.open_dir("").map_err(|e| e.to_string())?;
    for segment in parts {
        match current.stat_at(segment) {
            Ok(stat) => {
                if stat.info.kind != FileKind::Directory {
                    return Err(format!(
                        "export directory component '{segment}' is not a directory"
                    ));
                }
            }
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                current
                    .mkdir_at(segment, 0o700)
                    .map_err(|e| e.to_string())?;
            }
            Err(err) => return Err(err.to_string()),
        }
        current = current.open_dir(segment).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Export a DB workflow snapshot into a lossless, collision-free bundle directory (D39 §5.1).
///
/// Returns the sorted list of relative file/directory paths written inside `dir`.
pub(super) fn export_snapshot_to_dir(
    snapshot: &AdmittedDbSnapshot,
    dir: &Path,
    compact: bool,
    rename_id: Option<&str>,
) -> Result<Vec<String>, String> {
    ensure_private_dir(dir, &PrivateDirOptions::default()).map_err(|e| e.to_string())?;
    let root = Root::open(dir, true, None).map_err(|e| e.to_string())?;

    let payloads_val: Value =
        serde_json::from_str(&snapshot.record.payloads_json).map_err(|e| e.to_string())?;
    let payloads_obj = payloads_val
        .as_object()
        .ok_or_else(|| "payloads_json must be a JSON object".to_owned())?;

    let mut workflow: AuthoredWorkflow =
        validate_authored_bytes(snapshot.record.definition_json.as_bytes())
            .map_err(|issues| format_issues(&issues))?;
    if let Some(new_id) = rename_id {
        workflow.id = noko_workflow::model::WorkflowId::new(new_id).map_err(|e| e.to_string())?;
    }

    // 1. Compute OccupiedRoots (ASCII case-insensitive).
    let mut occupied_roots: BTreeSet<String> = BTreeSet::new();
    occupied_roots.insert("workflow.json".to_owned());
    for asset in &snapshot.assets {
        if let Some(first) = asset.relative_path.split('/').next() {
            occupied_roots.insert(first.to_ascii_lowercase());
        }
    }

    let mut written_paths: Vec<String> = Vec::new();
    let mut allocated_node_files: BTreeMap<String, String> = BTreeMap::new();

    // Map node_id -> concrete nodeType from current definition so re-import can promote cleanly.
    let mut node_types: BTreeMap<String, &'static str> = BTreeMap::new();
    for node in workflow.nodes.iter().chain(workflow.node_registry.iter()) {
        if let Some(nt) = concrete_node_type(&node.kind) {
            node_types.insert(node.id.as_str().to_owned(), nt);
        }
    }

    // 2 & 3. Allocate payload directory P and write sorted payloads with O_CREAT | O_EXCL.
    // Skip nodes that are already inline command nodes in workflow.json so re-importing preserves
    // the exact inline definition_json and payloads_json round-trip shape.
    let inline_command_nodes: BTreeSet<String> = workflow
        .nodes
        .iter()
        .chain(workflow.node_registry.iter())
        .filter_map(|n| match &n.kind {
            NodeKind::Command(cmd) if cmd.attributes.contains_key("command") => {
                Some(n.id.as_str().to_owned())
            }
            _ => None,
        })
        .collect();
    let exportable_payloads: BTreeMap<&str, &Value> = payloads_obj
        .iter()
        .filter(|(k, _)| !inline_command_nodes.contains(k.as_str()))
        .map(|(k, v)| (k.as_str(), v))
        .collect();
    if !exportable_payloads.is_empty() {
        let payload_root = allocate_payload_root(&occupied_roots);
        ensure_dir_chain(&root, std::slice::from_ref(&payload_root))?;
        let mut used_lower: BTreeSet<String> = BTreeSet::new();
        for (node_id, payload) in exportable_payloads {
            let filename = allocate_payload_filename(node_id, &mut used_lower);
            let rel_path = format!("{payload_root}/{filename}");
            let mut out_payload = payload.clone();
            if let Some(obj) = out_payload.as_object_mut()
                && !obj.contains_key("nodeType")
                && let Some(nt) = node_types.get(node_id)
            {
                obj.insert("nodeType".into(), Value::String((*nt).to_owned()));
            }
            let rendered = if compact {
                serde_json::to_string(&out_payload).map_err(|e| e.to_string())?
            } else {
                serde_json::to_string_pretty(&out_payload).map_err(|e| e.to_string())?
            };
            write_exclusive_file(&dir.join(&rel_path), rendered.as_bytes(), 0o600)?;
            allocated_node_files.insert(node_id.to_owned(), rel_path.clone());
            written_paths.push(rel_path);
        }
    }

    // 4. Rewrite payload-backed nodes in workflow.json as NodeKind::Registry { nodeFile, ... }.
    for node in workflow
        .nodes
        .iter_mut()
        .chain(workflow.node_registry.iter_mut())
    {
        let Some(allocated_rel) = allocated_node_files.get(node.id.as_str()) else {
            continue;
        };
        let mut req_env: BTreeSet<String> =
            extract_node_required_env(&node.kind).into_iter().collect();
        if let Some(arr) = payloads_obj
            .get(node.id.as_str())
            .and_then(|v| v.get("requiredEnvironment"))
            .and_then(Value::as_array)
        {
            for item in arr {
                if let Some(s) = item.as_str() {
                    req_env.insert(s.to_owned());
                }
            }
        }
        let (registry_kind, execution, repeat, input_filters, memories) = match &node.kind {
            NodeKind::Registry(existing) => (
                existing.registry_kind.clone(),
                existing.execution.clone(),
                existing.repeat.clone(),
                existing.input_filters.clone(),
                existing.memories.clone(),
            ),
            _ => (None, None, None, Vec::new(), Vec::new()),
        };
        node.kind = NodeKind::Registry(Box::new(RegistryNode {
            attributes: Map::new(),
            registry_kind,
            plugin: None,
            node_file: Some(allocated_rel.clone()),
            node_ref: None,
            execution,
            repeat,
            required_environment: req_env.into_iter().collect(),
            input_filters,
            memories,
        }));
    }

    // A renamed export keeps the key-sorted workflow.json that `workflow copy` emitted on main
    // (D-CUTOVER-JSON-ORDER); a plain export keeps the typed field order.
    let wf_value: Option<Value> = if rename_id.is_some() {
        let mut value = serde_json::to_value(&workflow).map_err(|e| e.to_string())?;
        value.sort_all_objects();
        Some(value)
    } else {
        None
    };
    let wf_rendered = match (&wf_value, compact) {
        (Some(value), true) => serde_json::to_string(value),
        (Some(value), false) => serde_json::to_string_pretty(value),
        (None, true) => serde_json::to_string(&workflow),
        (None, false) => serde_json::to_string_pretty(&workflow),
    }
    .map_err(|e| e.to_string())?;
    write_exclusive_file(&dir.join("workflow.json"), wf_rendered.as_bytes(), 0o600)?;
    written_paths.push("workflow.json".into());

    // 5. Reconstruct every workflow_assets row (dirs first in parent-before-child order, then files).
    let mut dirs: Vec<&WorkflowAsset> = snapshot
        .assets
        .iter()
        .filter(|a| a.kind == AssetKind::Dir)
        .collect();
    dirs.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    for asset in dirs {
        let parts = validate_asset_rel_parts(&asset.relative_path)?;
        ensure_dir_chain(&root, &parts)?;
        written_paths.push(asset.relative_path.clone());
    }

    let mut files: Vec<&WorkflowAsset> = snapshot
        .assets
        .iter()
        .filter(|a| a.kind == AssetKind::File)
        .collect();
    files.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    for asset in files {
        let parts = validate_asset_rel_parts(&asset.relative_path)?;
        let bytes = asset
            .content
            .as_deref()
            .ok_or_else(|| format!("file asset '{}' missing content", asset.relative_path))?;
        let expected_sha = asset
            .sha256
            .as_deref()
            .ok_or_else(|| format!("file asset '{}' missing sha256", asset.relative_path))?;
        let actual_sha = sha256_hex(bytes);
        if actual_sha != expected_sha {
            return Err(format!(
                "asset '{}' sha256 mismatch: expected {expected_sha}, got {actual_sha}",
                asset.relative_path
            ));
        }
        if parts.len() > 1 {
            ensure_dir_chain(&root, &parts[..parts.len() - 1])?;
        }
        let mode = if asset.is_executable { 0o700 } else { 0o600 };
        write_exclusive_file(&dir.join(&asset.relative_path), bytes, mode)?;
        written_paths.push(asset.relative_path.clone());
    }

    written_paths.sort();
    Ok(written_paths)
}

/// Export a single-file workflow (no payloads and no assets) as string; fail closed otherwise.
pub(super) fn export_single_file_string(
    snapshot: &AdmittedDbSnapshot,
    compact: bool,
) -> Result<String, String> {
    let payloads_val: Value =
        serde_json::from_str(&snapshot.record.payloads_json).map_err(|e| e.to_string())?;
    let has_payloads = payloads_val.as_object().is_none_or(|map| !map.is_empty());
    let has_assets = !snapshot.assets.is_empty();
    if has_payloads || has_assets {
        return Err(format!(
            "workflow '{}' has node payloads or bundle assets; use --dir <dir> for lossless export",
            snapshot.record.id
        ));
    }
    if compact {
        return Ok(snapshot.record.definition_json.clone());
    }
    let def_val: Value =
        serde_json::from_str(&snapshot.record.definition_json).map_err(|e| e.to_string())?;
    serde_json::to_string_pretty(&def_val).map_err(|e| e.to_string())
}

impl Invocation for Export {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let store = match LocalSessionStore::open(ctx) {
                Ok(store) => store,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let snapshot = match load_visible_db_snapshot(ctx, &store, &self.id, self.scope, true) {
                Ok(snapshot) => snapshot,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };

            if let Some(dir_arg) = &self.dir {
                let dir_path = resolve_input_path(&ctx.cwd, dir_arg);
                return match export_snapshot_to_dir(&snapshot, &dir_path, self.compact, None) {
                    Ok(files) => {
                        if self.output == "json" {
                            println!(
                                "{}",
                                json!({
                                    "id": snapshot.record.id,
                                    "dir": dir_path,
                                    "files": files,
                                })
                            );
                        } else {
                            println!("{}", dir_path.display());
                        }
                        ExitStatus::Success
                    }
                    Err(err) => {
                        eprintln!("{err}");
                        ExitStatus::Failure
                    }
                };
            }

            let rendered = match export_single_file_string(&snapshot, self.compact) {
                Ok(text) => text,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };

            if let Some(file_arg) = &self.file {
                let file_path = resolve_input_path(&ctx.cwd, file_arg);
                if let Some(parent) = file_path.parent()
                    && !parent.as_os_str().is_empty()
                    && let Err(err) = std::fs::create_dir_all(parent)
                {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
                if let Err(err) = std::fs::write(&file_path, rendered.as_bytes()) {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
                if self.output == "json" {
                    println!(
                        "{}",
                        json!({
                            "id": snapshot.record.id,
                            "file": file_path,
                        })
                    );
                } else {
                    println!("{}", file_path.display());
                }
                return ExitStatus::Success;
            }

            if self.output == "json" {
                let def_val: Value = match serde_json::from_str(&snapshot.record.definition_json) {
                    Ok(v) => v,
                    Err(err) => {
                        eprintln!("{err}");
                        return ExitStatus::Failure;
                    }
                };
                println!(
                    "{}",
                    json!({
                        "id": snapshot.record.id,
                        "definition": def_val,
                    })
                );
            } else {
                println!("{rendered}");
            }
            ExitStatus::Success
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::composition::execution::build::db_stage::materialize_bundle_for_db;
    use noko_store_sqlite::workflows::{WorkflowRecord, WorkflowSourceKind};
    use noko_workflow::validate::{PluginCatalog, ValidationContext};

    fn make_snapshot(
        id: &str,
        def_json: Value,
        payloads_json: Value,
        assets: Vec<WorkflowAsset>,
    ) -> AdmittedDbSnapshot {
        AdmittedDbSnapshot {
            record: WorkflowRecord {
                id: id.into(),
                definition_json: def_json.to_string(),
                payloads_json: payloads_json.to_string(),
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
        }
    }

    #[test]
    fn export_without_dir_fails_closed_when_payloads_or_assets_exist() {
        let with_payload = make_snapshot(
            "p-wf",
            json!({
                "id": "p-wf",
                "nodes": [{"id": "worker", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "worker"}]
            }),
            json!({"worker": {"nodeType": "agent", "promptTemplate": "hi"}}),
            vec![],
        );
        let err = export_single_file_string(&with_payload, false).unwrap_err();
        assert!(err.contains("--dir"), "unexpected error: {err}");

        let with_asset = make_snapshot(
            "a-wf",
            json!({
                "id": "a-wf",
                "nodes": [{"id": "worker", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "worker"}]
            }),
            json!({}),
            vec![WorkflowAsset::dir("image")],
        );
        let err = export_single_file_string(&with_asset, false).unwrap_err();
        assert!(err.contains("--dir"), "unexpected error: {err}");
    }

    #[test]
    fn export_dir_clean_uses_nodes_worker_json() {
        let tmp = tempfile::tempdir().unwrap();
        let out = tmp.path().join("clean-export");
        let snapshot = make_snapshot(
            "clean-wf",
            json!({
                "id": "clean-wf",
                "nodes": [{"id": "worker", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "worker"}]
            }),
            json!({"worker": {"nodeType": "agent", "promptTemplate": "hi"}}),
            vec![],
        );
        let files = export_snapshot_to_dir(&snapshot, &out, false, None).unwrap();
        assert!(files.contains(&"nodes/worker.json".to_owned()));
        assert!(out.join("nodes/worker.json").is_file());
        assert!(out.join("workflow.json").is_file());
    }

    #[test]
    fn export_dir_asset_at_nodes_falls_back_to_hidden_payloads_dir() {
        let tmp = tempfile::tempdir().unwrap();
        let out = tmp.path().join("nodes-blocked");
        let snapshot = make_snapshot(
            "blocked-wf",
            json!({
                "id": "blocked-wf",
                "nodes": [{"id": "worker", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "worker"}]
            }),
            json!({"worker": {"nodeType": "agent", "promptTemplate": "hi"}}),
            vec![
                WorkflowAsset::dir("nodes"),
                WorkflowAsset::file("nodes/worker.json", b"asset-data".to_vec(), false),
            ],
        );
        let files = export_snapshot_to_dir(&snapshot, &out, false, None).unwrap();
        assert!(files.contains(&".noko-exported-payloads/worker.json".to_owned()));
        assert_eq!(
            std::fs::read(out.join("nodes/worker.json")).unwrap(),
            b"asset-data"
        );
    }

    #[test]
    fn d39_export_round_trips_blocked_payload_directories() {
        let tmp = tempfile::tempdir().unwrap();
        let out = tmp.path().join("double-blocked");
        let snapshot = make_snapshot(
            "roundtrip-wf",
            json!({
                "id": "roundtrip-wf",
                "nodes": [
                    {
                        "id": "Worker",
                        "kind": "agent",
                        "stallRecovery": { "enabled": true, "stallThresholdSeconds": 60 }
                    },
                    {
                        "id": "worker",
                        "kind": "command"
                    },
                    {
                        "id": "reader",
                        "kind": "command"
                    }
                ],
                "steps": [
                    {"id": "s1", "nodeId": "Worker", "transitions": [{"toStepId": "s2"}]},
                    {"id": "s2", "nodeId": "worker", "transitions": [{"toStepId": "s3"}]},
                    {"id": "s3", "nodeId": "reader"}
                ]
            }),
            json!({
                "Worker": {
                    "nodeType": "agent",
                    "promptTemplate": "hello",
                    "requiredEnvironment": ["TOKEN"]
                },
                "worker": {
                    "nodeType": "command",
                    "command": { "executable": "nodes" },
                    "workingDirectory": "image"
                },
                "reader": {
                    "nodeType": "command",
                    "command": { "scriptPath": "app..data/input.txt" }
                }
            }),
            vec![
                WorkflowAsset::file("nodes", b"#!/bin/sh\necho ok\n".to_vec(), true),
                WorkflowAsset::file(".noko-exported-payloads", b"blocker".to_vec(), false),
                WorkflowAsset::dir("image"),
                WorkflowAsset::dir("app..data"),
                WorkflowAsset::file("app..data/input.txt", b"hello-data".to_vec(), false),
            ],
        );

        let files = export_snapshot_to_dir(&snapshot, &out, false, None).unwrap();
        assert!(
            files.contains(&".noko-exported-payloads-1/Worker.json".to_owned()),
            "expected .noko-exported-payloads-1/Worker.json, got {files:?}"
        );
        assert!(
            files.contains(&".noko-exported-payloads-1/worker-1.json".to_owned()),
            "expected case-collision suffix worker-1.json, got {files:?}"
        );
        assert!(out.join("image").is_dir());
        assert_eq!(
            std::fs::read(out.join("app..data/input.txt")).unwrap(),
            b"hello-data"
        );

        // Round-trip re-import via materialize_bundle_for_db.
        let catalog = PluginCatalog::default();
        let vctx = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let reimported = materialize_bundle_for_db(
            &out,
            |_| {
                Err(noko_registry::bundle::resolved::BundleError::Shared(
                    noko_registry::bundle::noderef::NodeRefError::Source("no parent".into()),
                ))
            },
            &vctx,
        )
        .unwrap();

        let re_def: Value = serde_json::from_str(&reimported.definition_json).unwrap();
        let re_payloads: Value = serde_json::from_str(&reimported.payloads_json).unwrap();
        assert_eq!(
            re_payloads["Worker"]["requiredEnvironment"],
            json!(["TOKEN"])
        );
        let worker_node = re_def["nodes"]
            .as_array()
            .unwrap()
            .iter()
            .find(|n| n["id"] == "Worker")
            .unwrap();
        assert_eq!(worker_node["stallRecovery"]["enabled"], json!(true));
        assert!(
            reimported
                .assets
                .iter()
                .any(|a| a.relative_path == "image" && a.kind == AssetKind::Dir)
        );
        assert!(
            reimported
                .assets
                .iter()
                .any(|a| a.relative_path == "app..data/input.txt" && a.kind == AssetKind::File)
        );
    }
}
