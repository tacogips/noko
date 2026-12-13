//! Resolve a workflow reference strictly from the configured SQLite database (D39 §4.4, §5.2.4).
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::OpenOptions,
    io::Write,
    path::{Component, Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FileKind, PrivateDirOptions, Root, ensure_private_dir};
use noko_registry::{
    catalog::{Catalog, CatalogError, CatalogScope, CatalogSource, DirectSource, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_store_sqlite::workflows::{
    AssetKind, CallerVisibility, PackageScope, WorkflowAsset, WorkflowListFilter, WorkflowRecord,
    WorkflowSourceKind, admission::sha256_hex, list_visible_workflows, lookup_visible_workflow,
    lookup_with_ephemeral_overlay, read_assets_with_ephemeral_overlay, read_package_sync_state,
    read_workflow_assets,
};
use noko_workflow::{
    model::{AuthoredWorkflow, NodeKind, RegistryNode, WorkflowId},
    validate::validate_authored_bytes,
};
use serde_json::{Map, Value};

use crate::composition::{Composition, session_store::LocalSessionStore};

pub(crate) enum WorkflowRef {
    Registered(String),
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ResolutionError {
    #[error("unknown workflow")]
    UnknownWorkflow,
    #[error("workflow is deactivated")]
    WorkflowDeactivated,
    #[error("pending package transaction or unsynced package store: {0}")]
    PendingPackageSync(String),
    #[error("workflow catalog error: {0}")]
    Store(String),
    #[error("catalog error: {0}")]
    Catalog(#[from] CatalogError),
}

/// Immutable, guard-verified workflow snapshot loaded from SQLite (`main.workflows` or `temp.ephemeral_workflows`).
#[derive(Debug, Clone)]
pub(crate) struct AdmittedDbSnapshot {
    pub record: WorkflowRecord,
    pub assets: Vec<WorkflowAsset>,
    #[allow(dead_code)]
    pub from_ephemeral: bool,
}

pub(crate) struct ResolvedCatalog {
    pub catalog: Arc<Catalog>,
    pub name: String,
    pub origin: String,
    pub id: WorkflowId,
}

/// Convert `WorkflowScope` into optional `PackageScope` for SQLite caller visibility.
#[must_use]
pub(crate) fn workflow_scope_to_package_scope(scope: WorkflowScope) -> Option<PackageScope> {
    match scope {
        WorkflowScope::Auto => None,
        WorkflowScope::User => Some(PackageScope::User),
        WorkflowScope::Project => Some(PackageScope::Project),
    }
}

/// Compute the administrative lockfile root for a canonical package store root (`<home>/.noko` for
/// user scope, `<project>` for project scope).
#[must_use]
pub(crate) fn lockfile_root_for(scope: PackageScope, canonical_store_root: &Path) -> PathBuf {
    match scope {
        PackageScope::User => canonical_store_root.to_path_buf(),
        PackageScope::Project => canonical_store_root
            .parent()
            .map_or_else(|| canonical_store_root.to_path_buf(), Path::to_path_buf),
    }
}

/// Build caller visibility for the current working directory and requested package scope.
#[must_use]
pub(crate) fn caller_visibility_for(cwd: &Path, scope: Option<PackageScope>) -> CallerVisibility {
    let project_store_root = std::fs::canonicalize(cwd)
        .ok()
        .map(|root| root.join(".noko").to_string_lossy().into_owned());
    CallerVisibility {
        project_store_root,
        requested_scope: scope,
    }
}

/// Resolve an active workflow strictly from SQLite under the D39 §5.2.4 guarded package reader fence.
pub(crate) fn resolve_db_workflow(
    ctx: &Composition,
    store: &LocalSessionStore,
    id: &str,
    scope: Option<PackageScope>,
    include_ephemeral: bool,
) -> Result<AdmittedDbSnapshot, ResolutionError> {
    let visibility = caller_visibility_for(&ctx.cwd, scope);

    if include_ephemeral {
        let ephemeral: Result<Option<AdmittedDbSnapshot>, noko_session::StoreError> =
            store.store.transaction(|tx| {
                let conn = tx.connection();
                match lookup_with_ephemeral_overlay(conn, id, &visibility) {
                    Ok(Some((record, true))) => {
                        let assets = read_assets_with_ephemeral_overlay(
                            conn,
                            &record.id,
                            record.revision,
                            true,
                        )
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                        Ok(Some(AdmittedDbSnapshot {
                            record,
                            assets,
                            from_ephemeral: true,
                        }))
                    }
                    Ok(_) => Ok(None),
                    Err(e) => Err(noko_session::StoreError::Backend(e.to_string())),
                }
            });
        if let Some(snapshot) = ephemeral.map_err(|e| ResolutionError::Store(e.to_string()))? {
            if !snapshot.record.active {
                return Err(ResolutionError::WorkflowDeactivated);
            }
            return Ok(snapshot);
        }
    }

    let initial = lookup_visible_workflow(&store.store, id, &visibility)
        .map_err(|e| ResolutionError::Store(e.to_string()))?
        .ok_or(ResolutionError::UnknownWorkflow)?;
    if !initial.active {
        return Err(ResolutionError::WorkflowDeactivated);
    }

    // User-owned rows are completely independent of package guards and package journals.
    if initial.source_kind == WorkflowSourceKind::User {
        let assets = read_workflow_assets(&store.store, &initial.id, initial.revision)
            .map_err(|e| ResolutionError::Store(e.to_string()))?;
        return Ok(AdmittedDbSnapshot {
            record: initial,
            assets,
            from_ephemeral: false,
        });
    }

    // Package-owned row: acquire StoreGuard::shared via InstalledReader, then re-read row +
    // package_sync_state + workflow_assets while holding the shared guard, and release immediately.
    let expected_owner = initial.package_owner().ok_or_else(|| {
        ResolutionError::Store("package workflow row missing owner metadata".into())
    })?;
    let store_root = PathBuf::from(&expected_owner.store_root);
    let reader = noko_pkg::installed::InstalledReader::new(
        store_root.join("packages"),
        lockfile_root_for(expected_owner.scope, &store_root),
    );
    let snapshot: Result<AdmittedDbSnapshot, ResolutionError> = reader
        .with_shared_guard_and_lock_digest(|_guard, observed_lock_digest| {
            let result = (|| -> Result<AdmittedDbSnapshot, ResolutionError> {
                let rechecked = lookup_visible_workflow(&store.store, id, &visibility)
                    .map_err(|e| ResolutionError::Store(e.to_string()))?
                    .ok_or(ResolutionError::UnknownWorkflow)?;
                if !rechecked.active {
                    return Err(ResolutionError::WorkflowDeactivated);
                }
                let actual_owner = rechecked.package_owner().ok_or_else(|| {
                    ResolutionError::PendingPackageSync("workflow owner changed during read".into())
                })?;
                if !actual_owner.same_identity(&expected_owner) {
                    return Err(ResolutionError::PendingPackageSync(
                        "workflow owner changed during guarded read".into(),
                    ));
                }
                let sync_state =
                    read_package_sync_state(&store.store, actual_owner.scope, &actual_owner.store_root)
                        .map_err(|e| ResolutionError::Store(e.to_string()))?
                        .ok_or_else(|| {
                            ResolutionError::PendingPackageSync(
                                "package store not synced to database; run 'noko package sync'"
                                    .into(),
                            )
                        })?;
                let observed_hex = observed_lock_digest
                    .map(|d| d.strip_prefix("sha256:").unwrap_or(d));
                if observed_hex != Some(sync_state.lock_digest.as_str()) {
                    return Err(ResolutionError::PendingPackageSync(
                        "package store lock digest does not match database sync state; run 'noko package sync'".into(),
                    ));
                }
                let assets = read_workflow_assets(&store.store, &rechecked.id, rechecked.revision)
                    .map_err(|e| ResolutionError::Store(e.to_string()))?;
                Ok(AdmittedDbSnapshot {
                    record: rechecked,
                    assets,
                    from_ephemeral: false,
                })
            })();
            Ok(result)
        })
        .map_err(|err| ResolutionError::PendingPackageSync(err.to_string()))?;
    snapshot
}

/// Stage an `AdmittedDbSnapshot` into an immutable, content-addressed private `0700` directory
/// under `<db_parent>/.noko/staged-workflows/` so repeated runs and resumes produce deterministic
/// `origin_id` / `authority` while any workflow mutation changes the directory key.
fn ensure_content_addressed_bundle(
    cache_root: &Path,
    snapshot: &AdmittedDbSnapshot,
) -> Result<PathBuf, ResolutionError> {
    static TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let id_hash = sha256_hex(snapshot.record.id.as_bytes());
    let digest_prefix: String = snapshot.record.digest.chars().take(16).collect();
    let target = cache_root.join(format!("wf-{}-{digest_prefix}", &id_hash[..12]));
    if target.join("workflow.json").is_file() {
        return Ok(target);
    }
    let seq = TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = cache_root.join(format!(".tmp-{}-{seq}", std::process::id()));
    stage_snapshot_to_dir(snapshot, &tmp)?;
    match std::fs::rename(&tmp, &target) {
        Ok(()) => Ok(target),
        Err(_) if target.join("workflow.json").is_file() => {
            let _ = std::fs::remove_dir_all(&tmp);
            Ok(target)
        }
        Err(err) => {
            let _ = std::fs::remove_dir_all(&tmp);
            Err(ResolutionError::Store(format!(
                "publish staged workflow bundle: {err}"
            )))
        }
    }
}

fn ensure_staged_cache_root(
    store: &LocalSessionStore,
) -> Result<(PathBuf, PathBuf), ResolutionError> {
    let db_parent = store
        .database_path
        .parent()
        .ok_or_else(|| ResolutionError::Store("database path has no parent".into()))?;
    let noko_dir = db_parent.join(".noko");
    ensure_private_dir(&noko_dir, &PrivateDirOptions::default())
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    let cache_root = noko_dir.join("staged-workflows");
    ensure_private_dir(&cache_root, &PrivateDirOptions::default())
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    let cache_root = cache_root
        .canonicalize()
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    let empty = cache_root.join("empty");
    ensure_private_dir(&empty, &PrivateDirOptions::default())
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    Ok((cache_root, empty))
}

/// Map a SQLite workflow record's provenance to the catalog scope used for callee ownership
/// authorization. User-owned and user-scoped package workflows map to `CatalogScope::User` so
/// authenticated API-key owners can bind and invoke them; project-scoped packages map to
/// `CatalogScope::Project`.
#[must_use]
fn catalog_scope_for(record: &WorkflowRecord) -> CatalogScope {
    match record.source_kind {
        WorkflowSourceKind::User => CatalogScope::User,
        WorkflowSourceKind::Package => match record.source_scope {
            Some(PackageScope::Project) => CatalogScope::Project,
            Some(PackageScope::User) | None => CatalogScope::User,
        },
    }
}

/// Resolve a target workflow from SQLite (plus caller-visible active DB workflows for external
/// callees) and materialize them into a private `0700` staged catalog with ZERO filesystem scanning.
pub(crate) fn stage_db_catalog(
    ctx: &Composition,
    store: &LocalSessionStore,
    workflow_id: &str,
    scope: WorkflowScope,
    include_ephemeral: bool,
) -> Result<(ResolvedCatalog, tempfile::TempDir), ResolutionError> {
    let db_scope = workflow_scope_to_package_scope(scope);
    let primary = resolve_db_workflow(ctx, store, workflow_id, db_scope, include_ephemeral)?;
    let (cache_root, empty) = ensure_staged_cache_root(store)?;
    let stage = tempfile::tempdir().map_err(|e| ResolutionError::Store(e.to_string()))?;

    let mut sources = Vec::new();
    let primary_dir = ensure_content_addressed_bundle(&cache_root, &primary)?;
    sources.push(DirectSource {
        scope: catalog_scope_for(&primary.record),
        name: primary.record.id.clone(),
        directory: primary_dir,
    });

    // Stage other caller-visible active DB workflows so external fanout/cross-workflow callees
    // resolve strictly from SQLite without scanning the host filesystem.
    let visibility = caller_visibility_for(&ctx.cwd, None);
    let visible = list_visible_workflows(
        &store.store,
        &WorkflowListFilter {
            visibility,
            source_kind: None,
            package_name: None,
            active: Some(true),
            query: None,
        },
    )
    .map_err(|e| ResolutionError::Store(e.to_string()))?;

    let mut seen_ids = BTreeSet::new();
    seen_ids.insert(primary.record.id.clone());
    for record in visible {
        if !seen_ids.insert(record.id.clone()) {
            continue;
        }
        let Ok(snapshot) = resolve_db_workflow(ctx, store, &record.id, None, false) else {
            continue;
        };
        if let Ok(dir) = ensure_content_addressed_bundle(&cache_root, &snapshot) {
            sources.push(DirectSource {
                scope: catalog_scope_for(&snapshot.record),
                name: snapshot.record.id,
                directory: dir,
            });
        }
    }

    let catalog = Catalog::new(
        empty.clone(),
        empty.clone(),
        MutableRegistry::new(empty.join("temporary-workflows"), empty.join("t")),
    )
    .with_direct_sources(sources);

    let entry = catalog
        .list()?
        .into_iter()
        .find(|e| {
            e.source == CatalogSource::Direct && e.candidate.workflow_name == primary.record.id
        })
        .ok_or(ResolutionError::UnknownWorkflow)?;
    let id = WorkflowId::new(&entry.workflow_id)
        .map_err(|e| ResolutionError::Store(format!("invalid workflow id: {e}")))?;
    Ok((
        ResolvedCatalog {
            catalog: Arc::new(catalog),
            name: primary.record.id,
            origin: entry.candidate.origin_id,
            id,
        },
        stage,
    ))
}

pub(crate) type VisibleDbCatalog = (
    Arc<Catalog>,
    BTreeMap<String, (String, WorkflowId)>,
    tempfile::TempDir,
);

/// Stage all caller-visible active DB workflows into a private `0700` catalog for `noko serve` /
/// GraphQL execution factory assembly with ZERO filesystem scanning.
pub(crate) fn stage_visible_db_catalog(
    ctx: &Composition,
    store: &LocalSessionStore,
) -> Result<VisibleDbCatalog, ResolutionError> {
    let (cache_root, empty) = ensure_staged_cache_root(store)?;
    let stage = tempfile::tempdir().map_err(|e| ResolutionError::Store(e.to_string()))?;

    let visibility = caller_visibility_for(&ctx.cwd, None);
    let visible = list_visible_workflows(
        &store.store,
        &WorkflowListFilter {
            visibility,
            source_kind: None,
            package_name: None,
            active: Some(true),
            query: None,
        },
    )
    .map_err(|e| ResolutionError::Store(e.to_string()))?;

    let mut sources = Vec::new();
    let mut seen_ids = BTreeSet::new();
    for record in visible {
        if !seen_ids.insert(record.id.clone()) {
            continue;
        }
        let Ok(snapshot) = resolve_db_workflow(ctx, store, &record.id, None, false) else {
            continue;
        };
        if let Ok(dir) = ensure_content_addressed_bundle(&cache_root, &snapshot) {
            sources.push(DirectSource {
                scope: catalog_scope_for(&snapshot.record),
                name: snapshot.record.id,
                directory: dir,
            });
        }
    }

    let catalog = Catalog::new(
        empty.clone(),
        empty.clone(),
        MutableRegistry::new(empty.join("temporary-workflows"), empty.join("t")),
    )
    .with_direct_sources(sources);

    let mut selectors = BTreeMap::new();
    for entry in catalog.list()? {
        if entry.source != CatalogSource::Direct {
            continue;
        }
        if let Ok(id) = WorkflowId::new(&entry.workflow_id) {
            selectors.insert(
                entry.candidate.workflow_name,
                (entry.candidate.origin_id, id),
            );
        }
    }
    Ok((Arc::new(catalog), selectors, stage))
}

fn allocate_payload_root(occupied_roots: &BTreeSet<String>) -> String {
    if !occupied_roots.contains("nodes") {
        return "nodes".to_owned();
    }
    if !occupied_roots.contains(".noko-staged-payloads") {
        return ".noko-staged-payloads".to_owned();
    }
    let mut k: usize = 1;
    loop {
        let candidate = format!(".noko-staged-payloads-{k}");
        if !occupied_roots.contains(&candidate) {
            return candidate;
        }
        k += 1;
    }
}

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

fn write_exclusive_file(path: &Path, bytes: &[u8], mode: u32) -> Result<(), ResolutionError> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(mode);
    }
    let mut file = opts
        .open(path)
        .map_err(|e| ResolutionError::Store(format!("create '{}': {e}", path.display())))?;
    file.write_all(bytes)
        .map_err(|e| ResolutionError::Store(format!("write '{}': {e}", path.display())))?;
    Ok(())
}

fn validate_asset_rel_parts(rel: &str) -> Result<Vec<String>, ResolutionError> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.ends_with('/')
        || rel.contains("//")
        || rel.contains('\\')
        || rel.contains('\0')
    {
        return Err(ResolutionError::Store(format!(
            "invalid relative asset path: {rel}"
        )));
    }
    let mut parts = Vec::new();
    for component in Path::new(rel).components() {
        match component {
            Component::Normal(segment) => {
                let s = segment.to_str().ok_or_else(|| {
                    ResolutionError::Store(format!("non-UTF-8 asset path: {rel}"))
                })?;
                if s == "." || s == ".." {
                    return Err(ResolutionError::Store(format!(
                        "traversal component in asset path: {rel}"
                    )));
                }
                parts.push(s.to_owned());
            }
            _ => {
                return Err(ResolutionError::Store(format!(
                    "disallowed component in asset path: {rel}"
                )));
            }
        }
    }
    if parts.is_empty() {
        return Err(ResolutionError::Store("empty asset path".into()));
    }
    Ok(parts)
}

fn ensure_dir_chain(root: &Root, parts: &[String]) -> Result<(), ResolutionError> {
    let mut current = root
        .open_dir("")
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    for segment in parts {
        match current.stat_at(segment) {
            Ok(stat) => {
                if stat.info.kind != FileKind::Directory {
                    return Err(ResolutionError::Store(format!(
                        "staged component '{segment}' is not a directory"
                    )));
                }
            }
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                current
                    .mkdir_at(segment, 0o700)
                    .map_err(|e| ResolutionError::Store(e.to_string()))?;
            }
            Err(err) => return Err(ResolutionError::Store(err.to_string())),
        }
        current = current
            .open_dir(segment)
            .map_err(|e| ResolutionError::Store(e.to_string()))?;
    }
    Ok(())
}

/// Materialize an `AdmittedDbSnapshot` into a private `0700` bundle directory (workflow.json +
/// payload nodeFiles + SHA-256-verified assets).
pub(crate) fn stage_snapshot_to_dir(
    snapshot: &AdmittedDbSnapshot,
    dir: &Path,
) -> Result<(), ResolutionError> {
    ensure_private_dir(dir, &PrivateDirOptions::default())
        .map_err(|e| ResolutionError::Store(e.to_string()))?;
    let root = Root::open(dir, true, None).map_err(|e| ResolutionError::Store(e.to_string()))?;

    let payloads_val: Value = serde_json::from_str(&snapshot.record.payloads_json)
        .map_err(|e| ResolutionError::Store(format!("payloads_json: {e}")))?;
    let payloads_obj = payloads_val
        .as_object()
        .ok_or_else(|| ResolutionError::Store("payloads_json must be a JSON object".into()))?;

    if payloads_obj.is_empty() {
        write_exclusive_file(
            &dir.join("workflow.json"),
            snapshot.record.definition_json.as_bytes(),
            0o600,
        )?;
    } else {
        let mut workflow: AuthoredWorkflow = validate_authored_bytes(
            snapshot.record.definition_json.as_bytes(),
        )
        .map_err(|issues| {
            ResolutionError::Store(
                issues
                    .iter()
                    .map(|i| format!("{}: {}", i.code, i.message))
                    .collect::<Vec<_>>()
                    .join("; "),
            )
        })?;

        let mut occupied_roots: BTreeSet<String> = BTreeSet::new();
        occupied_roots.insert("workflow.json".to_owned());
        for asset in &snapshot.assets {
            if let Some(first) = asset.relative_path.split('/').next() {
                occupied_roots.insert(first.to_ascii_lowercase());
            }
        }

        let mut allocated_node_files: BTreeMap<String, String> = BTreeMap::new();
        let mut node_types: BTreeMap<String, &'static str> = BTreeMap::new();
        for node in workflow.nodes.iter().chain(workflow.node_registry.iter()) {
            if let Some(nt) = concrete_node_type(&node.kind) {
                node_types.insert(node.id.as_str().to_owned(), nt);
            }
        }

        let payload_root = allocate_payload_root(&occupied_roots);
        ensure_dir_chain(&root, std::slice::from_ref(&payload_root))?;
        let mut sorted_payloads: BTreeMap<&str, &Value> = BTreeMap::new();
        for (k, v) in payloads_obj {
            sorted_payloads.insert(k.as_str(), v);
        }
        let mut used_lower: BTreeSet<String> = BTreeSet::new();
        for (node_id, payload) in sorted_payloads {
            let filename = allocate_payload_filename(node_id, &mut used_lower);
            let rel_path = format!("{payload_root}/{filename}");
            let mut out_payload = payload.clone();
            if let Some(obj) = out_payload.as_object_mut()
                && !obj.contains_key("nodeType")
                && let Some(nt) = node_types.get(node_id)
            {
                obj.insert("nodeType".into(), Value::String((*nt).to_owned()));
            }
            let rendered = serde_json::to_string(&out_payload)
                .map_err(|e| ResolutionError::Store(e.to_string()))?;
            write_exclusive_file(&dir.join(&rel_path), rendered.as_bytes(), 0o600)?;
            allocated_node_files.insert(node_id.to_owned(), rel_path);
        }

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

        let wf_rendered =
            serde_json::to_string(&workflow).map_err(|e| ResolutionError::Store(e.to_string()))?;
        write_exclusive_file(&dir.join("workflow.json"), wf_rendered.as_bytes(), 0o600)?;
    }

    let mut dirs: Vec<&WorkflowAsset> = snapshot
        .assets
        .iter()
        .filter(|a| a.kind == AssetKind::Dir)
        .collect();
    dirs.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    for asset in dirs {
        let parts = validate_asset_rel_parts(&asset.relative_path)?;
        ensure_dir_chain(&root, &parts)?;
    }

    let mut files: Vec<&WorkflowAsset> = snapshot
        .assets
        .iter()
        .filter(|a| a.kind == AssetKind::File)
        .collect();
    files.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    for asset in files {
        let parts = validate_asset_rel_parts(&asset.relative_path)?;
        let bytes = asset.content.as_deref().ok_or_else(|| {
            ResolutionError::Store(format!("asset '{}' missing content", asset.relative_path))
        })?;
        let expected_sha = asset.sha256.as_deref().ok_or_else(|| {
            ResolutionError::Store(format!("asset '{}' missing sha256", asset.relative_path))
        })?;
        let actual_sha = sha256_hex(bytes);
        if actual_sha != expected_sha {
            return Err(ResolutionError::Store(format!(
                "asset '{}' sha256 mismatch",
                asset.relative_path
            )));
        }
        if parts.len() > 1 {
            ensure_dir_chain(&root, &parts[..parts.len() - 1])?;
        }
        let mode = if asset.is_executable { 0o700 } else { 0o600 };
        write_exclusive_file(&dir.join(&asset.relative_path), bytes, mode)?;
    }

    Ok(())
}

/// Materialize a local bundle directory into the given SQLite store as a user-owned workflow
/// (used for isolated ephemeral drone/private-worker stores).
pub(crate) fn seed_bundle_into_db(store: &LocalSessionStore, dir: &Path) -> Result<String, String> {
    let mut allowed: BTreeSet<noko_workflow::model::PluginId> = BTreeSet::new();
    for id in noko_server::builtin_execution::LOCAL_DATA_BUILTINS
        .iter()
        .chain(
            [
                "noko/audio-segments",
                "noko/video-frames",
                "noko/typesafe-decision",
                "noko/handover-request",
                "noko/chat-reply-worker",
                "noko/cursor-sdk-worker",
                "noko/kiro-sdk-worker",
                "noko/muse-sdk-worker",
                "noko/opencode-sdk-worker",
                "noko/pi-sdk-worker",
            ]
            .iter(),
        )
    {
        if let Ok(pid) = noko_workflow::model::PluginId::new(*id) {
            allowed.insert(pid);
        }
    }
    let catalog = noko_workflow::validate::PluginCatalog { allowed };
    let vctx = noko_workflow::validate::ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let admitted = crate::composition::execution::build::db_stage::materialize_bundle_for_db(
        dir,
        |_| {
            Err(noko_registry::bundle::resolved::BundleError::Shared(
                noko_registry::bundle::noderef::NodeRefError::Source("no parent".into()),
            ))
        },
        &vctx,
    )
    .map_err(|e| e.to_string())?;
    let id = admitted.id.clone();
    noko_store_sqlite::workflows::register_user_workflow(&store.store, &admitted, true)
        .map_err(|e| e.to_string())?;
    Ok(id)
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use noko_sandbox::EnvMap;
    use noko_sqlitex::turso::params;

    /// Write an isolated `0600` `<root>/xdg/noko/config.toml` with `[paths]` under `<root>/data/`
    /// plus optional extra TOML sections, returning an `EnvMap` with `XDG_CONFIG_HOME` set.
    pub(crate) fn isolated_config_env(root: &Path, extra_toml: &str) -> EnvMap {
        use std::os::unix::fs::PermissionsExt;
        let xdg = root.join("xdg");
        let noko_cfg = xdg.join("noko");
        let data = root.join("data");
        for dir in [&xdg, &noko_cfg, &data] {
            std::fs::create_dir_all(dir).unwrap();
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let db = data.join("db/noko.sqlite");
        let artifacts = data.join("artifacts");
        let events = data.join("events");
        let web_auth = data.join("web-auth");
        let cfg = noko_cfg.join("config.toml");
        let mut body = format!(
            "[paths]\ndatabase = {:?}\nartifact_root = {:?}\nevent_root = {:?}\nweb_auth_root = {:?}\n",
            db.to_string_lossy().as_ref(),
            artifacts.to_string_lossy().as_ref(),
            events.to_string_lossy().as_ref(),
            web_auth.to_string_lossy().as_ref(),
        );
        if !extra_toml.is_empty() {
            body.push('\n');
            body.push_str(extra_toml);
            if !body.ends_with('\n') {
                body.push('\n');
            }
        }
        std::fs::write(&cfg, body).unwrap();
        std::fs::set_permissions(&cfg, std::fs::Permissions::from_mode(0o600)).unwrap();
        [("XDG_CONFIG_HOME".into(), xdg.to_string_lossy().into_owned())].into()
    }

    /// Seed a workflow bundle directory into SQLite for unit tests. Uses the full admission
    /// pipeline first; falls back to raw compact-JSON insertion when a test intentionally supplies
    /// an unauthorized plugin or invalid runtime config to assert `build::build` rejection.
    pub(crate) fn register_bundle(store: &LocalSessionStore, dir: &Path) -> String {
        if let Ok(id) = seed_bundle_into_db(store, dir) {
            return id;
        }
        let wf_path = if dir.is_dir() {
            dir.join("workflow.json")
        } else {
            dir.to_path_buf()
        };
        let raw = std::fs::read_to_string(&wf_path).unwrap();
        let val: Value = serde_json::from_str(&raw).unwrap();
        let id = val
            .get("id")
            .and_then(Value::as_str)
            .unwrap_or("fixture")
            .to_owned();
        let def_json = serde_json::to_string(&val).unwrap();
        let mut payloads = Map::new();
        if dir.is_dir() {
            for list_key in ["nodes", "nodeRegistry"] {
                if let Some(nodes) = val.get(list_key).and_then(Value::as_array) {
                    for node in nodes {
                        if let (Some(nid), Some(nf)) = (
                            node.get("id").and_then(Value::as_str),
                            node.get("nodeFile").and_then(Value::as_str),
                        ) && let Ok(text) = std::fs::read_to_string(dir.join(nf))
                            && let Ok(pv) = serde_json::from_str::<Value>(&text)
                        {
                            payloads.insert(nid.to_owned(), pv);
                        }
                    }
                }
            }
        }
        let payloads_json = serde_json::to_string(&Value::Object(payloads)).unwrap();
        let digest = sha256_hex(format!("{def_json}\n{payloads_json}").as_bytes());
        let _: () = store
            .store
            .transaction(|tx| {
                tx.connection()
                    .execute(
                        "INSERT OR REPLACE INTO workflows
                         (id, definition_json, payloads_json, digest, source_kind,
                          source_scope, source_store_root, source_package, source_package_version,
                          active, revision, created_at, updated_at)
                         VALUES (?1, ?2, ?3, ?4, 'user', NULL, NULL, NULL, NULL, 1, 1,
                                 '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')",
                        params![&id, &def_json, &payloads_json, &digest],
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                Ok(())
            })
            .unwrap();
        id
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{
        admit_workflow, register_user_workflow, set_workflow_active,
    };
    use noko_workflow::validate::{PluginCatalog, ValidationContext};

    fn isolated_ctx(root: &Path) -> Composition {
        use std::os::unix::fs::PermissionsExt;
        let xdg = root.join("xdg");
        let noko_cfg = xdg.join("noko");
        std::fs::create_dir_all(&noko_cfg).unwrap();
        std::fs::set_permissions(&noko_cfg, std::fs::Permissions::from_mode(0o700)).unwrap();
        let db = root.join("data/db/noko.sqlite");
        let cfg = noko_cfg.join("config.toml");
        std::fs::write(
            &cfg,
            format!("[paths]\ndatabase = {:?}\n", db.to_string_lossy().as_ref()),
        )
        .unwrap();
        std::fs::set_permissions(&cfg, std::fs::Permissions::from_mode(0o600)).unwrap();
        Composition::from_parts(
            Default::default(),
            [("XDG_CONFIG_HOME".into(), xdg.to_string_lossy().into_owned())].into(),
            root.to_path_buf(),
            root.to_path_buf(),
            root.join("app"),
            root.join("noko"),
        )
    }

    #[test]
    fn resolve_db_workflow_and_stage_catalog() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let ctx = isolated_ctx(&root);
        let store = LocalSessionStore::open(&ctx).unwrap();

        assert!(matches!(
            resolve_db_workflow(&ctx, &store, "unknown", None, false),
            Err(ResolutionError::UnknownWorkflow)
        ));

        let catalog = PluginCatalog::default();
        let vctx = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let wf = admit_workflow(
            r#"{"id":"example","nodes":[{"id":"n1","kind":"agent"}],"steps":[{"id":"s1","nodeId":"n1"}]}"#,
            "{}",
            &[],
            &vctx,
        )
        .unwrap();
        register_user_workflow(&store.store, &wf, false).unwrap();

        let (selected, _stage) =
            stage_db_catalog(&ctx, &store, "example", WorkflowScope::Auto, false).unwrap();
        assert_eq!(selected.id.as_str(), "example");
        assert_eq!(selected.name, "example");

        set_workflow_active(
            &store.store,
            "example",
            false,
            &caller_visibility_for(&root, None),
        )
        .unwrap();
        assert!(matches!(
            resolve_db_workflow(&ctx, &store, "example", None, false),
            Err(ResolutionError::WorkflowDeactivated)
        ));
    }
}
