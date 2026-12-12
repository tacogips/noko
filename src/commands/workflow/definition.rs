//! Durable definition history backed by SQLite (`noko workflow definition`, D39 §4.4).
#![forbid(unsafe_code)]

#[path = "definition_preview.rs"]
mod preview;

use std::{
    collections::{HashMap, HashSet},
    future::Future,
    pin::Pin,
};

use noko_cliargs::{Scanner, Token};
use noko_graphql::definition::sqlite::SqliteDefinitionStore;
use noko_registry::definition::{
    Document, DocumentError,
    service::{
        DefinitionLifecycleStore, DefinitionService, DefinitionSnapshot, DefinitionState,
        DiffTarget, ExportTarget, ImportMode, Revision, SourceBaseline,
    },
};
use noko_store_sqlite::workflows::{
    WorkflowListFilter, WorkflowSourceKind, admit_workflow, list_visible_workflows,
    read_workflow_assets, update_user_workflow,
};
use noko_workflow::validate::ValidationContext;
use preview::PreviewOrStore;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        execution::resolve::{AdmittedDbSnapshot, caller_visibility_for},
        session_store::LocalSessionStore,
    },
};

use super::db_helpers::{
    check_removed_flag, format_catalog_error, load_visible_db_snapshot, require_user_owned,
    trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Definition {
    action: String,
    name: String,
    values: HashMap<String, String>,
    flags: HashSet<String>,
}

pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    if !matches!(
        action,
        "history"
            | "show"
            | "diff"
            | "update"
            | "update-prompt"
            | "export"
            | "import"
            | "restore"
            | "undo"
            | "redo"
            | "prune"
            | "purge-history"
    ) {
        return Err(UsageError(format!("unknown definition action {action}")));
    }
    let catalog_path = format!("noko workflow definition {action}");
    let options = noko_surface::catalog()
        .iter()
        .flat_map(|row| row.bindings.iter())
        .find_map(|binding| match binding {
            noko_surface::Binding::Cli { path, options } if *path == catalog_path => Some(*options),
            _ => None,
        })
        .ok_or_else(|| UsageError("definition action is not catalogued".into()))?;
    let mut scanner = Scanner::new(argv);
    let mut name = None;
    let mut values = HashMap::new();
    let mut flags = HashSet::new();

    while let Some(token) = scanner.next_token() {
        if let Token::LongFlag(ref flag) = token {
            check_removed_flag(flag)?;
            if !options
                .iter()
                .any(|option| option.strip_prefix("--") == Some(flag.as_str()))
            {
                return Err(UsageError(format!(
                    "--{flag} is not applicable to definition {action}"
                )));
            }
        }
        match token {
            Token::Positional(v) if name.is_none() => name = Some(v),
            Token::LongFlag(flag)
                if matches!(
                    flag.as_str(),
                    "all-workflows" | "authored" | "dry-run" | "force" | "overwrite" | "yes"
                ) =>
            {
                flags.insert(flag);
            }
            Token::LongFlag(flag)
                if matches!(
                    flag.as_str(),
                    "actor"
                        | "actor-kind"
                        | "evidence"
                        | "expected-revision"
                        | "expected-version"
                        | "field"
                        | "file"
                        | "from"
                        | "from-file"
                        | "history-retention"
                        | "keep"
                        | "limit"
                        | "node"
                        | "output"
                        | "patch"
                        | "reason"
                        | "text"
                        | "text-file"
                        | "to"
                        | "to-source"
                        | "version"
                ) =>
            {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                if flag == "output" && !matches!(value.as_str(), "text" | "json" | "table") {
                    return Err(UsageError("invalid output format".into()));
                }
                values.insert(flag, value);
            }
            _ => return Err(UsageError("invalid definition arguments".into())),
        }
    }

    for key in values.keys() {
        let common = matches!(
            key.as_str(),
            "actor"
                | "actor-kind"
                | "evidence"
                | "expected-revision"
                | "expected-version"
                | "history-retention"
                | "output"
                | "reason"
        );
        let common =
            common && (!matches!(action, "history" | "show" | "diff") || key.as_str() == "output");
        let applicable = match action {
            "show" => matches!(key.as_str(), "version" | "field"),
            "history" => key == "limit",
            "diff" => matches!(key.as_str(), "from" | "to" | "to-source"),
            "update" => matches!(key.as_str(), "patch" | "file" | "from-file"),
            "update-prompt" => matches!(key.as_str(), "node" | "field" | "text" | "text-file"),
            "export" => matches!(key.as_str(), "to" | "file" | "version"),
            "import" => key == "from-file",
            "restore" => key == "version",
            "prune" => key == "keep",
            _ => false,
        };
        if !common && !applicable {
            return Err(UsageError(format!(
                "--{key} is not applicable to definition {action}"
            )));
        }
    }
    for flag in &flags {
        let applicable = matches!(flag.as_str(), "dry-run" | "yes")
            && !matches!(action, "history" | "show" | "diff")
            || flag == "force" && action == "import"
            || flag == "authored" && action == "show"
            || flag == "overwrite" && action == "export"
            || flag == "all-workflows" && matches!(action, "prune" | "purge-history");
        if !applicable {
            return Err(UsageError(format!(
                "--{flag} is not applicable to definition {action}"
            )));
        }
    }
    if action == "update-prompt"
        && values
            .get("field")
            .is_some_and(|field| field != "promptTemplate")
    {
        return Err(UsageError("unsupported prompt field".into()));
    }
    if flags.contains("all-workflows") && name.is_some() {
        return Err(UsageError(
            "--all-workflows cannot be combined with a workflow name".into(),
        ));
    }

    Ok(Box::new(Definition {
        action: action.into(),
        name: if flags.contains("all-workflows") {
            name.unwrap_or_default()
        } else {
            name.ok_or_else(|| UsageError("missing workflow".into()))?
        },
        values,
        flags,
    }))
}

fn document_from_snapshot(snapshot: &AdmittedDbSnapshot) -> Result<Document, String> {
    super::db_helpers::build_definition_document(
        &snapshot.record.definition_json,
        &snapshot.record.payloads_json,
    )
}

fn publish_document_to_catalog(
    ctx: &Composition,
    store: &LocalSessionStore,
    snapshot: &AdmittedDbSnapshot,
    document: &Document,
) -> Result<(), String> {
    require_user_owned(&snapshot.record).map_err(|e| format_catalog_error(&e))?;
    let raw_def = serde_json::to_string(&document.runtime.workflow).map_err(|e| e.to_string())?;
    let raw_payloads =
        serde_json::to_string(&document.runtime.node_payloads).map_err(|e| e.to_string())?;
    let catalog = trusted_plugin_catalog_for(ctx);
    let vctx = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let admitted = admit_workflow(&raw_def, &raw_payloads, &snapshot.assets, &vctx)
        .map_err(|e| format_catalog_error(&e))?;
    with_orphan_claim_retry(&store.store, || {
        update_user_workflow(&store.store, &admitted, None)
    })
    .map(|_| ())
    .map_err(|e| format_catalog_error(&e))
}

fn is_mutating_action(action: &str) -> bool {
    matches!(
        action,
        "update"
            | "update-prompt"
            | "import"
            | "restore"
            | "undo"
            | "redo"
            | "prune"
            | "purge-history"
    )
}

impl Invocation for Definition {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result = (|| -> Result<Value, String> {
                let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
                let all = self.flags.contains("all-workflows");
                let snapshots: Vec<AdmittedDbSnapshot> = if all {
                    let filter = WorkflowListFilter {
                        visibility: caller_visibility_for(&ctx.cwd, None),
                        source_kind: Some(WorkflowSourceKind::User),
                        package_name: None,
                        active: Some(true),
                        query: None,
                    };
                    let rows =
                        list_visible_workflows(&store.store, &filter).map_err(|e| e.to_string())?;
                    let mut out = Vec::with_capacity(rows.len());
                    for rec in rows {
                        let assets = read_workflow_assets(&store.store, &rec.id, rec.revision)
                            .map_err(|e| e.to_string())?;
                        out.push(AdmittedDbSnapshot {
                            record: rec,
                            assets,
                            from_ephemeral: false,
                        });
                    }
                    out
                } else {
                    vec![load_visible_db_snapshot(
                        ctx, &store, &self.name, None, true,
                    )?]
                };

                let mut results = Vec::new();
                for snapshot in snapshots {
                    let workflow_name = snapshot.record.id.clone();
                    let run = || -> Result<Value, String> {
                        let dry_run = self.flags.contains("dry-run");
                        if is_mutating_action(&self.action) {
                            require_user_owned(&snapshot.record)
                                .map_err(|e| format_catalog_error(&e))?;
                        }
                        let source = document_from_snapshot(&snapshot)?;
                        let actor_value = self.values.get("actor").map_or("cli", String::as_str);
                        let actor_encoded = self
                            .values
                            .get("actor-kind")
                            .map(|kind| json!({"actor": actor_value, "kind": kind}).to_string());
                        let actor = actor_encoded.as_deref().unwrap_or(actor_value);
                        let requested_revision = self
                            .values
                            .get("expected-revision")
                            .map(|s| s.parse::<i64>().map_err(|e| e.to_string()))
                            .transpose()?;
                        let retention = self
                            .values
                            .get("history-retention")
                            .map(|s| s.parse::<usize>().map_err(|e| e.to_string()))
                            .transpose()?;

                        let adapter = |revision| SqliteDefinitionStore {
                            store: store.store.clone(),
                            name: snapshot.record.id.clone(),
                            actor: actor.into(),
                            expected_revision: revision,
                            history_retention: retention,
                            result_revision: None,
                        };
                        let state = if dry_run {
                            match adapter(None).load_state().map_err(|e| format!("{e:?}"))? {
                                Some(state) => state,
                                None => {
                                    let revision = Revision {
                                        id: "preview-source".into(),
                                        document: serde_json::to_value(&source)
                                            .map_err(|e| e.to_string())?,
                                    };
                                    DefinitionState {
                                        snapshot: DefinitionSnapshot {
                                            current: revision.clone(),
                                            history: vec![revision],
                                            cursor: 0,
                                        },
                                        last_source: Some(SourceBaseline {
                                            version_id: "preview-source".into(),
                                            digest: source.digest().map_err(|e| e.to_string())?,
                                        }),
                                        pinned_versions: Default::default(),
                                        generation: 0,
                                    }
                                }
                            }
                        } else {
                            DefinitionService::new(adapter(None))
                                .seed_if_absent(&source, actor)
                                .map_err(|e| format!("{e:?}"))?
                        };
                        let generation =
                            i64::try_from(state.generation).map_err(|e| e.to_string())?;
                        if dry_run
                            && requested_revision.is_some_and(|requested| requested != generation)
                        {
                            return Err("definition revision conflict".into());
                        }
                        let make_resolver = || {
                            let overlay_path = std::path::PathBuf::from(format!(
                                "/db-workflows/{}",
                                snapshot.record.id
                            ));
                            let workflow_id_for_resolver =
                                noko_workflow::model::WorkflowId::new(&snapshot.record.id).ok();
                            let ctx_for_resolver = ctx.clone();
                            let visibility_for_resolver =
                                crate::composition::execution::resolve::caller_visibility_for(
                                    &ctx.cwd, None,
                                );
                            move |overlay| {
                                use noko_registry::bundle::resolved::{BundleSource, load_bundle};
                                let source = BundleSource::overlay(overlay_path.clone(), overlay)
                                    .map_err(|_| {
                                        noko_registry::definition::service::EditError::InvalidInput
                                    })?
                                    .with_definition_capture();
                                let store_for_resolver = LocalSessionStore::open(&ctx_for_resolver)
                                    .map_err(|_| {
                                        noko_registry::definition::service::EditError::InvalidInput
                                    })?;
                                let parent_cell = std::cell::RefCell::new(|parent_id: &str| {
                                    super::db_helpers::resolve_db_parent(
                                        &ctx_for_resolver,
                                        &store_for_resolver,
                                        &visibility_for_resolver,
                                        parent_id,
                                    )
                                });
                                let shared_nodes =
                                    crate::composition::execution::build::db_stage::ParentBackedSharedNodes(
                                        &parent_cell,
                                    );
                                load_bundle(
                                    source,
                                    workflow_id_for_resolver.as_ref(),
                                    None,
                                    16 * 1024 * 1024,
                                    &shared_nodes,
                                    |parent_ref| (parent_cell.borrow_mut())(parent_ref.as_str()),
                                )
                                .map_err(|_| {
                                    noko_registry::definition::service::EditError::InvalidInput
                                })
                            }
                        };
                        let service = DefinitionService::new(PreviewOrStore::new(
                            adapter(Some(requested_revision.unwrap_or(generation))),
                            dry_run.then(|| state.clone()),
                        ))
                        .with_authored_resolver(make_resolver());
                        let current = &state.snapshot.current.id;
                        let expected = self.values.get("expected-version").unwrap_or(current);
                        let reason_value = self
                            .values
                            .get("reason")
                            .map_or("CLI definition operation", String::as_str);
                        let reason_encoded = self.values.get("evidence").map(|evidence| {
                            let mut reason = json!({"reason": reason_value, "evidence": evidence});
                            reason.sort_all_objects();
                            reason.to_string()
                        });
                        let reason = reason_encoded.as_deref().unwrap_or(reason_value);
                        let version = self.values.get("version").map(String::as_str);

                        match self.action.as_str() {
                            "history" => {
                                let limit = self
                                    .values
                                    .get("limit")
                                    .map(|v| v.parse::<usize>())
                                    .transpose()
                                    .map_err(|e| e.to_string())?
                                    .unwrap_or(usize::MAX);
                                let versions: Vec<_> = state
                                    .snapshot
                                    .history
                                    .iter()
                                    .rev()
                                    .take(limit)
                                    .map(|v| &v.id)
                                    .collect();
                                Ok(json!({"current": current, "versions": versions}))
                            }
                            "show" => {
                                let document =
                                    service.show(version).map_err(|e| format!("{e:?}"))?;
                                let value = if self.flags.contains("authored") {
                                    document.authored_view().map_err(|e| e.to_string())?
                                } else {
                                    serde_json::to_value(document).map_err(|e| e.to_string())?
                                };
                                if let Some(field) = self.values.get("field") {
                                    value
                                        .pointer(field)
                                        .cloned()
                                        .ok_or_else(|| format!("field not found: {field}"))
                                } else {
                                    Ok(value)
                                }
                            }
                            "diff" => {
                                let from = self
                                    .values
                                    .get("from")
                                    .map_or(DiffTarget::Current, |v| DiffTarget::Version(v));
                                let to_source =
                                    match self.values.get("to-source").map(String::as_str) {
                                        None | Some("false") => false,
                                        Some("true") => true,
                                        Some(_) => {
                                            return Err("--to-source must be true or false".into());
                                        }
                                    };
                                let to = if to_source {
                                    DiffTarget::Source(&source)
                                } else {
                                    self.values
                                        .get("to")
                                        .map_or(DiffTarget::Current, |v| DiffTarget::Version(v))
                                };
                                let diff = service.diff(from, to).map_err(|e| format!("{e:?}"))?;
                                Ok(json!(
                                    diff.iter().map(|d| format!("{d:?}")).collect::<Vec<_>>()
                                ))
                            }
                            "update" => {
                                let text = if let Some(file) = self
                                    .values
                                    .get("file")
                                    .or_else(|| self.values.get("from-file"))
                                {
                                    std::fs::read_to_string(ctx.cwd.join(file))
                                        .map_err(|e| e.to_string())?
                                } else {
                                    self.values
                                        .get("patch")
                                        .ok_or("patch or file is required")?
                                        .clone()
                                };
                                let operations = parse_patch(&text)?;
                                let preview_svc = DefinitionService::new(PreviewOrStore::new(
                                    adapter(None),
                                    Some(state.clone()),
                                ))
                                .with_authored_resolver(make_resolver());
                                let preview_res = preview_svc
                                    .update(expected, reason, &operations)
                                    .map_err(|e| format!("{e:?}"))?;
                                let candidate_doc: Document =
                                    serde_json::from_value(preview_res.current.document.clone())
                                        .map_err(|e| e.to_string())?;
                                if dry_run {
                                    return Ok(json!({"version": preview_res.current.id}));
                                }
                                publish_document_to_catalog(
                                    ctx,
                                    &store,
                                    &snapshot,
                                    &candidate_doc,
                                )?;
                                let result = service
                                    .update(expected, reason, &operations)
                                    .map_err(|e| format!("{e:?}"))?;
                                Ok(json!({"version": result.current.id}))
                            }
                            "update-prompt" => {
                                if service
                                    .show(None)
                                    .map_err(|e| format!("{e:?}"))?
                                    .is_derived()
                                {
                                    return Err(DocumentError::DerivedPrompt.to_string());
                                }
                                let text = if let Some(file) = self.values.get("text-file") {
                                    std::fs::read_to_string(ctx.cwd.join(file))
                                        .map_err(|e| e.to_string())?
                                } else {
                                    self.values
                                        .get("text")
                                        .ok_or("text or text-file is required")?
                                        .clone()
                                };
                                let preview_svc = DefinitionService::new(PreviewOrStore::new(
                                    adapter(None),
                                    Some(state.clone()),
                                ))
                                .with_authored_resolver(make_resolver());
                                let preview_res = if let Some(node) = self.values.get("node") {
                                    preview_svc.update_node_prompt(expected, reason, node, &text)
                                } else {
                                    preview_svc.update_prompt(expected, reason, &text)
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                let candidate_doc: Document =
                                    serde_json::from_value(preview_res.current.document.clone())
                                        .map_err(|e| e.to_string())?;
                                if dry_run {
                                    return Ok(json!({"version": preview_res.current.id}));
                                }
                                publish_document_to_catalog(
                                    ctx,
                                    &store,
                                    &snapshot,
                                    &candidate_doc,
                                )?;
                                let result = if let Some(node) = self.values.get("node") {
                                    service.update_node_prompt(expected, reason, node, &text)
                                } else {
                                    service.update_prompt(expected, reason, &text)
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                Ok(json!({"version": result.current.id}))
                            }
                            "export" => {
                                let destination = self
                                    .values
                                    .get("to")
                                    .or_else(|| self.values.get("file"))
                                    .ok_or("export destination is required")?;
                                let path = ctx.cwd.join(destination);
                                let parent = path.parent().ok_or("invalid destination")?;
                                let name = path
                                    .file_name()
                                    .and_then(|s| s.to_str())
                                    .ok_or("invalid destination")?;
                                let root = noko_fsafe::Root::open(parent, true, None)
                                    .map_err(|e| e.to_string())?;
                                let files = if dry_run {
                                    service
                                        .export(version, ExportTarget::Files)
                                        .map_err(|e| e.to_string())?
                                } else if self.flags.contains("overwrite") {
                                    let staging = tempfile::Builder::new()
                                        .prefix(".noko-export-")
                                        .tempdir_in(parent)
                                        .map_err(|e| e.to_string())?;
                                    let stage_name = staging
                                        .path()
                                        .file_name()
                                        .and_then(|s| s.to_str())
                                        .ok_or("invalid staging directory")?;
                                    let stage_root =
                                        root.open_dir(stage_name).map_err(|e| e.to_string())?;
                                    let files = service
                                        .export(
                                            version,
                                            ExportTarget::NewDirectory {
                                                parent: &stage_root,
                                                name: "bundle",
                                            },
                                        )
                                        .map_err(|e| e.to_string())?;
                                    let staged = format!("{stage_name}/bundle");
                                    let backup = format!("{stage_name}/previous");
                                    let existed = path.exists();
                                    if existed {
                                        root.open_dir(name).map_err(|e| e.to_string())?;
                                        root.rename_exclusive(name, &backup)
                                            .map_err(|e| e.to_string())?;
                                    }
                                    if let Err(error) = root.rename_exclusive(&staged, name) {
                                        if existed
                                            && let Err(rollback) =
                                                root.rename_exclusive(&backup, name)
                                        {
                                            let retained = staging.keep();
                                            return Err(format!(
                                                "{error}; rollback failed: {rollback}; previous bundle retained at {}",
                                                retained.join("previous").display()
                                            ));
                                        }
                                        return Err(error.to_string());
                                    }
                                    files
                                } else {
                                    service
                                        .export(
                                            version,
                                            ExportTarget::NewDirectory {
                                                parent: &root,
                                                name,
                                            },
                                        )
                                        .map_err(|e| e.to_string())?
                                };
                                Ok(json!({
                                    "destination": path,
                                    "files": files.iter().map(|f| &f.path).collect::<Vec<_>>()
                                }))
                            }
                            "import" => {
                                let mode = if self.flags.contains("force") {
                                    ImportMode::Force {
                                        expected_version_id: expected,
                                        reason,
                                    }
                                } else {
                                    ImportMode::Check
                                };
                                let imported = self
                                    .values
                                    .get("from-file")
                                    .map(|path| {
                                        let bytes = std::fs::read(ctx.cwd.join(path))
                                            .map_err(|e| e.to_string())?;
                                        Document::decode(&bytes).map_err(|e| e.to_string())
                                    })
                                    .transpose()?;
                                let target_doc = imported.as_ref().unwrap_or(&source);
                                if !dry_run {
                                    publish_document_to_catalog(
                                        ctx, &store, &snapshot, target_doc,
                                    )?;
                                }
                                let r = service
                                    .import_definition(target_doc, mode, actor)
                                    .map_err(|e| format!("{e:?}"))?;
                                Ok(json!({
                                    "outcome": format!("{:?}", r.outcome),
                                    "version": r.state.snapshot.current.id
                                }))
                            }
                            "restore" | "undo" | "redo" => {
                                let preview_svc = DefinitionService::new(PreviewOrStore::new(
                                    adapter(None),
                                    Some(state.clone()),
                                ))
                                .with_authored_resolver(make_resolver());
                                let preview_res = match self.action.as_str() {
                                    "restore" => preview_svc.restore(
                                        expected,
                                        reason,
                                        version.ok_or("version is required")?,
                                    ),
                                    "undo" => preview_svc.undo(expected, reason),
                                    _ => preview_svc.redo(expected, reason),
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                let candidate_doc: Document =
                                    serde_json::from_value(preview_res.current.document.clone())
                                        .map_err(|e| e.to_string())?;
                                if dry_run {
                                    return Ok(json!({"version": preview_res.current.id}));
                                }
                                publish_document_to_catalog(
                                    ctx,
                                    &store,
                                    &snapshot,
                                    &candidate_doc,
                                )?;
                                let r = match self.action.as_str() {
                                    "restore" => service.restore(
                                        expected,
                                        reason,
                                        version.ok_or("version is required")?,
                                    ),
                                    "undo" => service.undo(expected, reason),
                                    _ => service.redo(expected, reason),
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                Ok(json!({"version": r.current.id}))
                            }
                            "prune" | "purge-history" => {
                                let r = if self.action == "prune" {
                                    service.prune(
                                        self.values
                                            .get("keep")
                                            .map_or(Ok(0), |s| s.parse::<usize>())
                                            .map_err(|e| e.to_string())?,
                                        actor,
                                        reason,
                                        dry_run,
                                    )
                                } else {
                                    service.purge_history(actor, reason, dry_run)
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                Ok(json!({"removed": r.removed, "dryRun": r.dry_run}))
                            }
                            _ => unreachable!(),
                        }
                    };
                    let result = run()?;
                    if !all {
                        return Ok(result);
                    }
                    results.push(json!({"workflow": workflow_name, "result": result}));
                }
                Ok(json!({"workflows": results}))
            })();

            match result {
                Ok(mut value) => {
                    if self.flags.contains("dry-run")
                        && let Some(object) = value.as_object_mut()
                    {
                        object.insert("dryRun".into(), true.into());
                    }
                    value.sort_all_objects();
                    if self.values.get("output").is_some_and(|v| v == "json") {
                        println!("{value}");
                    } else if self.values.get("output").is_some_and(|v| v == "table") {
                        print_table(&value);
                    } else {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(&value).unwrap_or_default()
                        );
                    }
                    ExitStatus::Success
                }
                Err(e) => {
                    eprintln!("{e}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

fn print_table(value: &Value) {
    println!("FIELD\tVALUE");
    match value {
        Value::Object(object) => {
            for (key, value) in object {
                println!("{}\t{}", key, table_value(value));
            }
        }
        Value::Array(array) => {
            for (index, value) in array.iter().enumerate() {
                println!("{}\t{}", index, table_value(value));
            }
        }
        value => println!("value\t{}", table_value(value)),
    }
}

fn table_value(value: &Value) -> String {
    value.to_string().replace('\t', "\\t").replace('\n', "\\n")
}

fn parse_patch(text: &str) -> Result<Vec<noko_registry::definition::patch::Operation>, String> {
    use noko_registry::definition::patch::Operation;
    if text.len() > 1024 * 1024 {
        return Err("patch is too large".into());
    }
    let value: Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
    let rows = value
        .as_array()
        .filter(|a| a.len() <= 1024)
        .ok_or("patch must be an array")?;
    rows.iter()
        .map(|row| {
            let o = row.as_object().ok_or("invalid patch")?;
            let path = o
                .get("path")
                .and_then(|v| v.as_str())
                .ok_or("patch path is required")?
                .to_string();
            let value = || {
                o.get("value")
                    .cloned()
                    .ok_or_else(|| "patch value is required".to_string())
            };
            match o.get("op").and_then(|v| v.as_str()) {
                Some("add") if o.len() == 3 => Ok(Operation::Add {
                    path,
                    value: value()?,
                }),
                Some("replace") if o.len() == 3 => Ok(Operation::Replace {
                    path,
                    value: value()?,
                }),
                Some("test") if o.len() == 3 => Ok(Operation::Test {
                    path,
                    value: value()?,
                }),
                Some("remove") if o.len() == 2 => Ok(Operation::Remove { path }),
                _ => Err("invalid patch operation".into()),
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{PackageScope, WorkflowRecord};

    #[test]
    fn definition_rejects_removed_flags() {
        for flag in [
            "--session-store",
            "--workflow-definition-dir",
            "--mutable",
            "--exclude-mutable",
        ] {
            let argv = vec!["demo".into(), flag.into(), "/tmp/x".into()];
            assert!(parse("show", &argv).is_err(), "{flag} must be rejected");
            assert!(parse("update", &argv).is_err(), "{flag} must be rejected");
        }
    }

    #[test]
    fn definition_publish_rejects_package_owned_row() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let ctx = Composition::from_parts(
            Default::default(),
            Default::default(),
            root.clone(),
            root.clone(),
            root.join("app"),
            root.join("noko"),
        );
        let store = LocalSessionStore::open(&ctx).unwrap();
        let snapshot = AdmittedDbSnapshot {
            record: WorkflowRecord {
                id: "pkg-wf".into(),
                definition_json: json!({
                    "id": "pkg-wf",
                    "nodes": [{"id": "n1", "kind": "agent"}],
                    "steps": [{"id": "s1", "nodeId": "n1"}]
                })
                .to_string(),
                payloads_json: "{}".into(),
                digest: "0".repeat(64),
                source_kind: WorkflowSourceKind::Package,
                source_scope: Some(PackageScope::User),
                source_store_root: Some(root.join(".noko").to_string_lossy().into_owned()),
                source_package: Some("demo-pkg".into()),
                source_package_version: Some("1.0.0".into()),
                active: true,
                revision: 1,
                created_at: "2026-01-01T00:00:00Z".into(),
                updated_at: "2026-01-01T00:00:00Z".into(),
            },
            assets: vec![],
            from_ephemeral: false,
        };
        let doc = document_from_snapshot(&snapshot).unwrap();
        let err = publish_document_to_catalog(&ctx, &store, &snapshot, &doc).unwrap_err();
        assert!(
            err.contains("ownership conflict"),
            "expected ownership conflict, got: {err}"
        );
    }
}
