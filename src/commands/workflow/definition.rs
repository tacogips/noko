//! Durable definition history backed by the session store.
//! Typed actor-kind and evidence audit fields are deferred to hardening; they
//! are currently encoded as JSON in the actor and reason fields respectively.
//! Definition actions expose only their catalog-bound options.
//! An all-workflows selection cannot be combined with a name or definition directory.
#[path = "definition_preview.rs"]
mod preview;
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, execution::resolve, session_store::LocalSessionStore},
};
use noko_cliargs::{Scanner, Token};
use noko_graphql::definition::sqlite::SqliteDefinitionStore;
use noko_registry::{
    catalog::{WorkflowQuery, WorkflowScope},
    definition::{
        Document,
        service::{
            DefinitionLifecycleStore, DefinitionService, DiffTarget, ExportTarget, ImportMode,
        },
    },
};
use preview::PreviewOrStore;
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    path::PathBuf,
    pin::Pin,
};
use tokio_util::sync::CancellationToken;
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
        if let Token::LongFlag(ref flag) = token
            && !options
                .iter()
                .any(|option| option.strip_prefix("--") == Some(flag.as_str()))
        {
            return Err(UsageError(format!(
                "--{flag} is not applicable to definition {action}"
            )));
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
                        | "session-store"
                        | "text"
                        | "text-file"
                        | "to"
                        | "to-source"
                        | "version"
                        | "workflow-definition-dir"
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
                | "session-store"
                | "workflow-definition-dir"
        );
        let common = common
            && (!matches!(action, "history" | "show" | "diff")
                || matches!(
                    key.as_str(),
                    "output" | "session-store" | "workflow-definition-dir"
                ));
        let applicable = match action {
            "show" => matches!(key.as_str(), "version" | "field"),
            "history" => key == "limit",
            "diff" => matches!(key.as_str(), "from" | "to" | "to-source"),
            "update" => matches!(key.as_str(), "patch" | "file" | "from-file"),
            "update-prompt" => matches!(key.as_str(), "node" | "text" | "text-file"),
            "export" => matches!(key.as_str(), "to" | "file" | "version"),
            "import" => key == "from-file",
            "restore" => key == "version",
            "prune" => key == "keep",
            _ => false,
        };
        if !common && !applicable {
            return Err(UsageError(format!(
                "--{key} is not applicable to definition {}",
                action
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
                "--{flag} is not applicable to definition {}",
                action
            )));
        }
    }
    if flags.contains("all-workflows")
        && (name.is_some() || values.contains_key("workflow-definition-dir"))
    {
        return Err(UsageError(
            "--all-workflows cannot be combined with a workflow or --workflow-definition-dir"
                .into(),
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
impl Invocation for Definition {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result = (|| -> Result<serde_json::Value, String> {
                let dir = self
                    .values
                    .get("workflow-definition-dir")
                    .map(PathBuf::from);
                let all = self.flags.contains("all-workflows");
                let selections = if all {
                    let home = ctx.app_root.join("workflows");
                    let registry = noko_registry::mutable::MutableRegistry::new(
                        home.join("temporary-workflows"),
                        ctx.app_root.join("tmp"),
                    );
                    let catalog = std::sync::Arc::new(noko_registry::catalog::Catalog::new(
                        ctx.cwd.clone(),
                        home,
                        registry,
                    ));
                    catalog
                        .list()
                        .map_err(|e| e.to_string())?
                        .into_iter()
                        .filter(|entry| entry.candidate.active)
                        .map(|entry| {
                            let query = WorkflowQuery {
                                name: entry.candidate.workflow_name.clone(),
                                scope: WorkflowScope::Auto,
                                origin_id: Some(entry.candidate.origin_id.clone()),
                                include_deactivated: false,
                            };
                            let (_, bundle) =
                                catalog.load_resolved(&query).map_err(|e| e.to_string())?;
                            Ok(resolve::ResolvedCatalog {
                                catalog: catalog.clone(),
                                name: query.name,
                                origin: entry.candidate.origin_id,
                                id: bundle.workflow.id.clone(),
                            })
                        })
                        .collect::<Result<Vec<_>, String>>()?
                } else {
                    vec![
                        resolve::resolve(
                            resolve::classify(&self.name, dir.as_deref(), &ctx.cwd),
                            &ctx.cwd,
                            &ctx.app_root,
                            WorkflowScope::Auto,
                        )
                        .map_err(|e| e.to_string())?,
                    ]
                };
                let mut results = Vec::new();
                for selected in selections {
                    let workflow_name = selected.name.clone();
                    let run = || -> Result<serde_json::Value, String> {
                        let query = WorkflowQuery {
                            name: selected.name,
                            scope: WorkflowScope::Auto,
                            origin_id: Some(selected.origin.clone()),
                            include_deactivated: false,
                        };
                        let (_, bundle) = selected
                            .catalog
                            .load_resolved(&query)
                            .map_err(|e| e.to_string())?;
                        let source = if let Some(pin) = &bundle.source_pin {
                            selected
                                .catalog
                                .open_pinned_definition(pin)
                                .map_err(|e| e.to_string())?
                        } else {
                            let path = &bundle.configured_workflow_directory;
                            let source =
                                noko_registry::bundle::resolved::BundleSource::direct(path)
                                    .map_err(|e| e.to_string())?
                                    .with_definition_capture();
                            let loaded = noko_registry::bundle::resolved::load_bundle(
                                source,
                                Some(&selected.id),
                                None,
                                16 * 1024 * 1024,
                                &CatalogShared(&selected.catalog),
                                |id| catalog_parent(&selected.catalog, id.as_str()),
                            )
                            .map_err(|e| e.to_string())?;
                            Document::from_bundle(&loaded).map_err(|e| e.to_string())?
                        };
                        let store_path = self.values.get("session-store").map(PathBuf::from);
                        let store = LocalSessionStore::open(store_path.as_deref(), ctx)
                            .map_err(|e| e.to_string())?;
                        let actor_value = self.values.get("actor").map_or("cli", String::as_str);
                        let actor_encoded = self.values.get("actor-kind").map(|kind| {
                            serde_json::json!({"actor": actor_value, "kind": kind}).to_string()
                        });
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
                            name: selected.origin.clone(),
                            actor: actor.into(),
                            expected_revision: revision,
                            history_retention: retention,
                            result_revision: None,
                        };
                        let state = if self.flags.contains("dry-run") {
                            match adapter(None).load_state().map_err(|e| format!("{e:?}"))? {
                                Some(state) => state,
                                None => {
                                    use noko_registry::definition::service::{
                                        DefinitionSnapshot, DefinitionState, Revision,
                                        SourceBaseline,
                                    };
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
                        let overlay_path = bundle
                            .configured_workflow_directory
                            .canonicalize()
                            .map_err(|e| e.to_string())?;
                        let catalog = selected.catalog.clone();
                        let workflow_id = selected.id.clone();
                        let dry_run = self.flags.contains("dry-run");
                        if dry_run
                            && requested_revision.is_some_and(|requested| requested != generation)
                        {
                            return Err("definition revision conflict".into());
                        }
                        let service = DefinitionService::new(PreviewOrStore::new(
                            adapter(Some(requested_revision.unwrap_or(generation))),
                            dry_run.then(|| state.clone()),
                        ))
                        .with_authored_resolver(move |overlay| {
                            use noko_registry::bundle::resolved::{BundleSource, load_bundle};
                            let source = BundleSource::overlay(overlay_path.clone(), overlay)
                                .map_err(|_| {
                                    noko_registry::definition::service::EditError::InvalidInput
                                })?
                                .with_definition_capture();
                            load_bundle(
                                source,
                                Some(&workflow_id),
                                None,
                                16 * 1024 * 1024,
                                &CatalogShared(&catalog),
                                |id| catalog_parent(&catalog, id.as_str()),
                            )
                            .map_err(|_| {
                                noko_registry::definition::service::EditError::InvalidInput
                            })
                        });
                        let current = &state.snapshot.current.id;
                        let expected = self.values.get("expected-version").unwrap_or(current);
                        let reason_value = self
                            .values
                            .get("reason")
                            .map_or("CLI definition operation", String::as_str);
                        let reason_encoded = self.values.get("evidence").map(|evidence| {
                            serde_json::json!({"reason": reason_value, "evidence": evidence})
                                .to_string()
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
                                Ok(serde_json::json!({"current": current, "versions": versions}))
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
                                Ok(serde_json::json!(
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
                                let result = service
                                    .update(expected, reason, &operations)
                                    .map_err(|e| format!("{e:?}"))?;
                                Ok(serde_json::json!({"version":result.current.id}))
                            }
                            "update-prompt" => {
                                let text = if let Some(file) = self.values.get("text-file") {
                                    std::fs::read_to_string(ctx.cwd.join(file))
                                        .map_err(|e| e.to_string())?
                                } else {
                                    self.values
                                        .get("text")
                                        .ok_or("text or text-file is required")?
                                        .clone()
                                };
                                let result = if let Some(node) = self.values.get("node") {
                                    service.update_node_prompt(expected, reason, node, &text)
                                } else {
                                    service.update_prompt(expected, reason, &text)
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                Ok(serde_json::json!({"version":result.current.id}))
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
                                Ok(
                                    serde_json::json!({"destination":path,"files":files.iter().map(|f| &f.path).collect::<Vec<_>>()}),
                                )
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
                                let r = service
                                    .import_definition(
                                        imported.as_ref().unwrap_or(&source),
                                        mode,
                                        actor,
                                    )
                                    .map_err(|e| format!("{e:?}"))?;
                                Ok(
                                    serde_json::json!({"outcome": format!("{:?}", r.outcome), "version": r.state.snapshot.current.id}),
                                )
                            }
                            "restore" | "undo" | "redo" => {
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
                                Ok(serde_json::json!({"version":r.current.id}))
                            }
                            "prune" | "purge-history" => {
                                let dry = self.flags.contains("dry-run");
                                let r = if self.action == "prune" {
                                    service.prune(
                                        self.values
                                            .get("keep")
                                            .map_or(Ok(0), |s| s.parse::<usize>())
                                            .map_err(|e| e.to_string())?,
                                        actor,
                                        reason,
                                        dry,
                                    )
                                } else {
                                    service.purge_history(actor, reason, dry)
                                }
                                .map_err(|e| format!("{e:?}"))?;
                                Ok(serde_json::json!({"removed":r.removed,"dryRun":r.dry_run}))
                            }
                            _ => unreachable!(),
                        }
                    };
                    let result = run()?;
                    if !all {
                        return Ok(result);
                    }
                    results.push(serde_json::json!({"workflow": workflow_name, "result": result}));
                }
                Ok(serde_json::json!({"workflows": results}))
            })();
            match result {
                Ok(mut value) => {
                    if self.flags.contains("dry-run")
                        && let Some(object) = value.as_object_mut()
                    {
                        object.insert("dryRun".into(), true.into());
                    }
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

fn print_table(value: &serde_json::Value) {
    println!("FIELD\tVALUE");
    match value {
        serde_json::Value::Object(object) => {
            for (key, value) in object {
                println!("{}\t{}", key, table_value(value));
            }
        }
        serde_json::Value::Array(array) => {
            for (index, value) in array.iter().enumerate() {
                println!("{}\t{}", index, table_value(value));
            }
        }
        value => println!("value\t{}", table_value(value)),
    }
}

fn table_value(value: &serde_json::Value) -> String {
    value.to_string().replace('\t', "\\t").replace('\n', "\\n")
}

struct CatalogShared<'a>(&'a noko_registry::catalog::Catalog);

fn catalog_bundle(
    catalog: &noko_registry::catalog::Catalog,
    id: &str,
) -> Result<
    noko_registry::bundle::resolved::ResolvedBundle,
    noko_registry::bundle::noderef::NodeRefError,
> {
    let fail = || {
        noko_registry::bundle::noderef::NodeRefError::Source(
            "referenced workflow unavailable".into(),
        )
    };
    let entries: Vec<_> = catalog
        .list()
        .map_err(|_| fail())?
        .into_iter()
        .filter(|entry| entry.workflow_id == id)
        .collect();
    let candidates: Vec<_> = entries
        .iter()
        .map(|entry| {
            let mut candidate = entry.candidate.clone();
            candidate.workflow_name = id.to_owned();
            candidate
        })
        .collect();
    let candidate = noko_registry::catalog::resolve_workflow(
        &WorkflowQuery {
            name: id.to_owned(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        },
        &candidates,
    )
    .map_err(|_| fail())?;
    let entry = entries
        .iter()
        .find(|entry| entry.candidate.origin_id == candidate.origin_id)
        .ok_or_else(fail)?;
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            name: entry.candidate.workflow_name.clone(),
            scope: WorkflowScope::Auto,
            origin_id: Some(entry.candidate.origin_id.clone()),
            include_deactivated: false,
        })
        .map_err(|_| fail())?;
    if bundle.workflow.id.as_str() != id {
        return Err(fail());
    }
    Ok(bundle)
}

fn catalog_parent(
    catalog: &noko_registry::catalog::Catalog,
    id: &str,
) -> Result<
    noko_registry::bundle::resolved::BundleSource,
    noko_registry::bundle::resolved::BundleError,
> {
    let bundle = catalog_bundle(catalog, id)?;
    noko_registry::bundle::resolved::BundleSource::direct(&bundle.configured_workflow_directory)
        .map_err(Into::into)
}

impl noko_registry::bundle::noderef::SharedNodeSource for CatalogShared<'_> {
    fn check_activation(
        &self,
        id: &str,
    ) -> Result<(), noko_registry::bundle::noderef::NodeRefError> {
        catalog_bundle(self.0, id).map(|_| ())
    }
    fn load_node(
        &self,
        id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, noko_registry::bundle::noderef::NodeRefError> {
        use noko_registry::bundle::noderef::NodeRefError;
        let bundle = catalog_bundle(self.0, id)?;
        if let Some((_, payload)) = bundle
            .node_payloads
            .iter()
            .find(|(key, _)| key.as_str() == node_id)
        {
            return Ok(payload.clone());
        }
        let node = bundle
            .workflow
            .node_registry
            .iter()
            .chain(&bundle.workflow.nodes)
            .find(|node| node.id.as_str() == node_id)
            .ok_or_else(|| NodeRefError::Source("shared node unavailable".into()))?;
        serde_json::to_value(&node.kind)
            .map_err(|_| NodeRefError::Source("shared node unavailable".into()))
    }
    fn load_materialized_node(
        &self,
        id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, noko_registry::bundle::noderef::NodeRefError> {
        self.load_node(id, node_id)
    }
}

fn parse_patch(text: &str) -> Result<Vec<noko_registry::definition::patch::Operation>, String> {
    use noko_registry::definition::patch::Operation;
    if text.len() > 1024 * 1024 {
        return Err("patch is too large".into());
    }
    let value: serde_json::Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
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
