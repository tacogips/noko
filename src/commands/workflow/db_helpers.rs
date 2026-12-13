//! Shared SQLite workflow catalog helpers for `noko workflow` subcommands (D39).
#![forbid(unsafe_code)]

use std::{
    collections::{BTreeMap, BTreeSet},
    io::Read,
    path::{Path, PathBuf},
};

use noko_registry::bundle::{
    loader::AuthoredOverlay,
    noderef::NodeRefError,
    resolved::{BundleError, BundleSource},
};
use noko_store_sqlite::{
    SqliteStore,
    workflows::{
        AdmittedWorkflow, AssetKind, CallerVisibility, PackageScope, WorkflowCatalogError,
        WorkflowSourceKind, admit_workflow, lookup_visible_workflow, read_workflow_assets,
    },
};
use noko_workflow::{
    model::PluginId,
    validate::{
        PluginCatalog, ValidationContext, ValidationIssue, validate_authored_bytes,
        validate_authored_toml, validate_authored_yaml,
    },
};
use serde_json::Value;

use crate::{
    commands::UsageError,
    composition::{
        Composition,
        execution::{
            build::db_stage::materialize_bundle_for_db,
            resolve::{AdmittedDbSnapshot, caller_visibility_for, resolve_db_workflow},
        },
        package_sync::resolve_orphan_claim_outside_tx,
        session_store::LocalSessionStore,
    },
};

pub(super) const MAX_WORKFLOW_INPUT_BYTES: u64 = 16 * 1024 * 1024;

/// Reject legacy CLI flags removed under D39 with exit code 2 (`UsageError`).
pub(super) fn check_removed_flag(flag: &str) -> Result<(), UsageError> {
    if matches!(
        flag,
        "workflow-definition-dir" | "session-store" | "mutable" | "exclude-mutable"
    ) {
        return Err(UsageError(format!(
            "--{flag} has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands"
        )));
    }
    Ok(())
}

/// Parse `--scope auto|user|project` into `Option<PackageScope>`.
pub(super) fn parse_package_scope(value: &str) -> Result<Option<PackageScope>, UsageError> {
    match value {
        "auto" => Ok(None),
        "user" => Ok(Some(PackageScope::User)),
        "project" => Ok(Some(PackageScope::Project)),
        _ => Err(UsageError("invalid scope".into())),
    }
}

/// Build the host's trusted `PluginCatalog` for `DefaultValidator::validate_with_payloads`,
/// including all built-in plugins and enabled admitted linked/installed plugins.
pub(crate) fn trusted_plugin_catalog_for(ctx: &Composition) -> PluginCatalog {
    let mut allowed: BTreeSet<PluginId> = noko_server::builtin_execution::LOCAL_DATA_BUILTINS
        .iter()
        .chain(
            [
                "noko/audio-segments",
                "noko/video-frames",
                "noko/typesafe-decision",
                "noko/handover-request",
                "noko/chat-persona-router",
                "noko/chat-reply-worker",
                "noko/claude-sdk-worker",
                "noko/codex-sdk-worker",
                "noko/cursor-sdk-worker",
                "noko/gemini-sdk-worker",
                "noko/kiro-sdk-worker",
                "noko/muse-sdk-worker",
                "noko/opencode-sdk-worker",
                "noko/pi-sdk-worker",
                "noko/sdk-worker",
                "noko/git-commit",
                "noko/git-publish-branch",
                "noko/git-push",
                "noko/git-push-local-v1",
                "noko/git-pull",
                "noko/git-checkout",
                "noko/git-branch",
                "noko/git-merge",
                "noko/git-status",
                "noko/git-diff",
                "noko/git-tag",
                "noko/gmail-read",
                "noko/home-assistant-read",
                "noko/home-assistant-write",
                "noko/improve-workflow-apply",
                "noko/improve-workflow-context",
                "noko/private-workflow",
                "noko/routine-complete",
                "noko/routine-create",
                "noko/routine-delete",
                "noko/routine-get",
                "noko/routine-list",
                "noko/routine-update-status",
                "noko/speech-to-text",
                "noko/text-to-speech",
                "noko/web-collect",
                "noko/workflow-create-register-run",
                "noko/write-intent-store",
            ]
            .iter(),
        )
        .filter_map(|id| PluginId::new(*id).ok())
        .collect();
    if let (Ok(stores), Ok(admission)) = (
        crate::composition::execution::host::plugin_stores(ctx, &ctx.cwd),
        crate::composition::execution::host::plugin_admission_for(ctx),
    ) {
        for store in &stores {
            let Ok(snapshot) = store.read() else {
                continue;
            };
            let lifecycle = noko_plugin::lifecycle::PluginLifecycle::new(store, &admission);
            for record in snapshot.records().filter(|record| record.enabled()) {
                let Ok(admitted) = lifecycle.admit_enabled(record.id()) else {
                    continue;
                };
                for action in admitted.manifest().actions() {
                    for workflow_id in &action.workflow_ids {
                        if let Ok(pid) = PluginId::new(workflow_id) {
                            allowed.insert(pid);
                        }
                    }
                    if let Ok(pid) =
                        PluginId::new(format!("{}/{}", record.id().as_str(), action.name))
                    {
                        allowed.insert(pid);
                    }
                    if let Ok(pid) = PluginId::new(&action.name) {
                        allowed.insert(pid);
                    }
                }
            }
        }
    }
    PluginCatalog { allowed }
}

/// Format validation issues into a human-readable single string.
pub(super) fn format_issues(issues: &[ValidationIssue]) -> String {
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

/// Load a caller-visible workflow snapshot from SQLite.
///
/// Active rows are loaded through `resolve_db_workflow` (enforcing the D39 §5.2.4 guarded
/// package-row reader fence). When `allow_deactivated` is true, deactivated rows are also
/// returned with their revision assets.
pub(super) fn load_visible_db_snapshot(
    ctx: &Composition,
    store: &LocalSessionStore,
    id: &str,
    scope: Option<PackageScope>,
    allow_deactivated: bool,
) -> Result<AdmittedDbSnapshot, String> {
    let visibility = caller_visibility_for(&ctx.cwd, scope);
    let initial = lookup_visible_workflow(&store.store, id, &visibility)
        .map_err(|e| e.to_string())?
        .ok_or_else(|| format!("unknown workflow '{id}'"))?;
    if initial.active {
        return resolve_db_workflow(ctx, store, id, scope, false).map_err(|e| e.to_string());
    }
    if !allow_deactivated {
        return Err(format!("workflow '{id}' is deactivated"));
    }
    let assets = read_workflow_assets(&store.store, &initial.id, initial.revision)
        .map_err(|e| e.to_string())?;
    Ok(AdmittedDbSnapshot {
        record: initial,
        assets,
        from_ephemeral: false,
    })
}

/// Resolve an `extends` parent workflow strictly from caller-visible SQLite rows.
pub(super) fn resolve_db_parent(
    ctx: &Composition,
    store: &LocalSessionStore,
    visibility: &CallerVisibility,
    parent_id: &str,
) -> Result<BundleSource, BundleError> {
    let parent_err = |msg: String| BundleError::Shared(NodeRefError::Source(msg));
    let snapshot = resolve_db_workflow(ctx, store, parent_id, visibility.requested_scope, false)
        .map_err(|e| parent_err(e.to_string()))?;
    let mut files: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    let def_json = snapshot.record.definition_json.clone();
    files.insert("workflow.json".into(), def_json.as_bytes().to_vec());
    if let (Ok(def_val), Ok(payloads_val)) = (
        serde_json::from_str::<Value>(&def_json),
        serde_json::from_str::<Value>(&snapshot.record.payloads_json),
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
    for asset in snapshot.assets {
        if asset.kind == AssetKind::File
            && let Some(bytes) = asset.content
        {
            files.insert(asset.relative_path, bytes);
        }
    }
    let overlay = AuthoredOverlay::new(files).map_err(|e| parent_err(e.to_string()))?;
    BundleSource::overlay(
        PathBuf::from(format!("/db-workflow/{}", snapshot.record.id)),
        overlay,
    )
    .map_err(|e| parent_err(e.to_string()))
}

/// Execute a SQLite catalog mutation, retrying once after cleaning up a provably orphaned
/// pre-journal package claim outside the transaction (D39 §5.2.2).
pub(super) fn with_orphan_claim_retry<T>(
    store: &SqliteStore,
    mut op: impl FnMut() -> Result<T, WorkflowCatalogError>,
) -> Result<T, WorkflowCatalogError> {
    match op() {
        Ok(val) => Ok(val),
        Err(WorkflowCatalogError::WorkflowIdClaimed { claim }) => {
            match resolve_orphan_claim_outside_tx(store, &claim, None) {
                Ok(true) => op(),
                Ok(false) => Err(WorkflowCatalogError::WorkflowIdClaimed { claim }),
                Err(msg) => Err(WorkflowCatalogError::Store(
                    noko_session::StoreError::Backend(msg),
                )),
            }
        }
        Err(err) => Err(err),
    }
}

/// Apply an optional `--id` override to an admitted workflow, re-validating and recomputing digest.
pub(super) fn apply_id_override(
    admitted: AdmittedWorkflow,
    id_override: Option<&str>,
    validation_ctx: &ValidationContext<'_>,
) -> Result<AdmittedWorkflow, String> {
    let Some(new_id) = id_override else {
        return Ok(admitted);
    };
    let mut def_val: Value =
        serde_json::from_str(&admitted.definition_json).map_err(|e| e.to_string())?;
    let obj = def_val
        .as_object_mut()
        .ok_or_else(|| "workflow definition must be a JSON object".to_owned())?;
    obj.remove("workflowId");
    obj.insert("id".into(), Value::String(new_id.to_owned()));
    let raw_def = serde_json::to_string(&def_val).map_err(|e| e.to_string())?;
    admit_workflow(
        &raw_def,
        &admitted.payloads_json,
        &admitted.assets,
        validation_ctx,
    )
    .map_err(|e| e.to_string())
}

/// Materialize and validate a workflow from a file, bundle directory, or stdin (`-`).
pub(super) fn materialize_path_or_stdin(
    ctx: &Composition,
    store: &LocalSessionStore,
    source: &str,
    id_override: Option<&str>,
    validation_ctx: &ValidationContext<'_>,
) -> Result<AdmittedWorkflow, String> {
    if source == "-" {
        let mut bytes = Vec::new();
        std::io::stdin()
            .take(MAX_WORKFLOW_INPUT_BYTES + 1)
            .read_to_end(&mut bytes)
            .map_err(|e| format!("failed reading workflow from stdin: {e}"))?;
        if bytes.len() as u64 > MAX_WORKFLOW_INPUT_BYTES {
            return Err("workflow input from stdin exceeds 16 MiB limit".into());
        }
        let authored = match validate_authored_bytes(&bytes) {
            Ok(w) => w,
            Err(json_issues) => {
                if let Ok(text) = std::str::from_utf8(&bytes) {
                    validate_authored_yaml(text)
                        .or_else(|_| validate_authored_toml(text))
                        .map_err(|_| format_issues(&json_issues))?
                } else {
                    return Err(format_issues(&json_issues));
                }
            }
        };
        let raw_def = serde_json::to_string(&authored).map_err(|e| e.to_string())?;
        let admitted = admit_workflow(&raw_def, "{}", &[], validation_ctx)
            .map_err(|e| format_catalog_error(&e))?;
        return apply_id_override(admitted, id_override, validation_ctx);
    }

    let path = resolve_input_path(&ctx.cwd, Path::new(source));
    let visibility = caller_visibility_for(&ctx.cwd, None);
    let admitted = materialize_bundle_for_db(
        &path,
        |parent_id| resolve_db_parent(ctx, store, &visibility, parent_id),
        validation_ctx,
    )
    .map_err(|e| e.to_string())?;
    apply_id_override(admitted, id_override, validation_ctx)
}

pub(super) fn resolve_input_path(cwd: &Path, path: &Path) -> PathBuf {
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        cwd.join(path)
    }
}

/// Build a `noko_registry::definition::Document` from compact DB `(definition_json, payloads_json)`,
/// including any `nodeFile` payloads in `authored_files` so inline overlay edits resolve cleanly.
pub(super) fn build_definition_document(
    definition_json: &str,
    payloads_json: &str,
) -> Result<noko_registry::definition::Document, String> {
    use noko_registry::definition::{Document, Runtime};
    use noko_workflow::{model::NodeId, validate::NodePayloads};
    use std::collections::BTreeMap;

    let workflow = validate_authored_bytes(definition_json.as_bytes())
        .map_err(|issues| format_issues(&issues))?;
    let payloads_val: Value = serde_json::from_str(payloads_json).map_err(|e| e.to_string())?;
    let mut node_payloads = NodePayloads::new();
    if let Some(obj) = payloads_val.as_object() {
        for (k, v) in obj {
            let id = NodeId::new(k).map_err(|e| e.to_string())?;
            node_payloads.insert(id, v.clone());
        }
    }
    let mut authored_files = BTreeMap::new();
    authored_files.insert("workflow.json".into(), definition_json.to_owned());
    if let Ok(def_val) = serde_json::from_str::<Value>(definition_json) {
        for key in ["nodes", "nodeRegistry"] {
            if let Some(items) = def_val.get(key).and_then(Value::as_array) {
                for item in items {
                    let Some(id_str) = item.get("id").and_then(Value::as_str) else {
                        continue;
                    };
                    let Some(file) = item.get("nodeFile").and_then(Value::as_str) else {
                        continue;
                    };
                    if let Ok(nid) = NodeId::new(id_str)
                        && let Some(payload) = node_payloads.get(&nid)
                    {
                        let text = serde_json::to_string(payload).map_err(|e| e.to_string())?;
                        authored_files.insert(file.to_owned(), text);
                    }
                }
            }
        }
    }
    Ok(Document {
        format_version: 1,
        runtime: Runtime {
            workflow,
            node_payloads,
            package_manifest: None,
        },
        authored_files,
    })
}

/// Record a `SqliteDefinitionStore` version snapshot after a successful catalog register/update/import
/// so `noko workflow versions|version|restore` tracks every user workflow revision.
pub(super) fn record_definition_version(
    store: &LocalSessionStore,
    admitted: &AdmittedWorkflow,
    summary: &str,
    authored_source: Option<&Path>,
) -> Result<(), String> {
    use noko_graphql::definition::sqlite::SqliteDefinitionStore;
    use noko_registry::definition::service::{
        DefinitionLifecycleStore, DefinitionService, ImportMode,
    };

    let mut doc = build_definition_document(&admitted.definition_json, &admitted.payloads_json)?;
    if let Some(source) = authored_source {
        let wf_file = if source.is_dir() {
            source.join("workflow.json")
        } else {
            source.to_path_buf()
        };
        if let Ok(raw) = std::fs::read_to_string(&wf_file)
            && noko_workflow::inherit::riela::is_derived(raw.as_bytes())
        {
            doc.authored_files.clear();
            doc.authored_files.insert("workflow.json".into(), raw);
        }
    }
    let make_store = |expected_revision| SqliteDefinitionStore {
        store: store.store.clone(),
        name: admitted.id.clone(),
        actor: "cli".into(),
        expected_revision,
        history_retention: None,
        result_revision: None,
    };
    let existing = make_store(None)
        .load_state()
        .map_err(|e| format!("{e:?}"))?;
    match existing {
        None => {
            let service = DefinitionService::new(make_store(None));
            service
                .import_definition(&doc, ImportMode::Check, "cli")
                .map_err(|e| format!("{e:?}"))?;
        }
        Some(state) => {
            let service = DefinitionService::new(make_store(None));
            let mode = ImportMode::Force {
                expected_version_id: state.snapshot.current.id.as_str(),
                reason: summary,
            };
            service
                .import_definition(&doc, mode, "cli")
                .map_err(|e| format!("{e:?}"))?;
        }
    }
    Ok(())
}

/// Format a `WorkflowCatalogError` with detailed validation diagnostics when present.
pub(super) fn format_catalog_error(err: &WorkflowCatalogError) -> String {
    match err {
        WorkflowCatalogError::ValidationFailed(issues) => {
            format!("workflow validation failed: {}", format_issues(issues))
        }
        other => other.to_string(),
    }
}

/// Reject mutations targeting a `source_kind = 'package'` row with `OwnershipConflict`.
pub(super) fn require_user_owned(
    record: &noko_store_sqlite::workflows::WorkflowRecord,
) -> Result<(), WorkflowCatalogError> {
    if record.source_kind == WorkflowSourceKind::Package {
        return Err(WorkflowCatalogError::OwnershipConflict {
            id: record.id.clone(),
            reason: "workflow is package-owned; manage it via 'noko package' commands".into(),
        });
    }
    Ok(())
}
