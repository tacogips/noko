//! Bulk/single file-to-DB workflow importer (`noko workflow import`).
#![forbid(unsafe_code)]

use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

use noko_cliargs::{Scanner, Token};
use noko_registry::bundle::{
    loader::AuthoredOverlay,
    noderef::NodeRefError,
    resolved::{BundleError, BundleSource},
};
use noko_store_sqlite::workflows::{
    AdmittedWorkflow, AssetKind, WorkflowRecord, import_user_workflows_atomic,
};
use noko_workflow::validate::ValidationContext;
use serde_json::json;
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        execution::{build::db_stage::materialize_bundle_for_db, resolve::caller_visibility_for},
        session_store::LocalSessionStore,
    },
};

use super::db_helpers::{
    check_removed_flag, format_catalog_error, record_definition_version, resolve_db_parent,
    resolve_input_path, trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Import {
    paths: Vec<PathBuf>,
    overwrite: bool,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut paths = Vec::new();
    let mut overwrite = false;
    let mut output = "text".to_owned();

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) => paths.push(PathBuf::from(value)),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "overwrite" {
                    overwrite = true;
                    continue;
                }
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "output" if matches!(value.as_str(), "text" | "json") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow import arguments".into())),
        }
    }

    if paths.is_empty() {
        return Err(UsageError(
            "workflow import requires at least one path".into(),
        ));
    }

    Ok(Box::new(Import {
        paths,
        overwrite,
        output,
    }))
}

fn is_supported_workflow_file(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .is_some_and(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "json" | "yaml" | "yml" | "toml"
            )
        })
}

/// Discover workflow files and bundle directories from user-provided import paths.
pub(super) fn discover_import_sources(
    cwd: &Path,
    inputs: &[PathBuf],
) -> Result<Vec<PathBuf>, String> {
    let mut discovered = Vec::new();
    for raw in inputs {
        let path = resolve_input_path(cwd, raw);
        let meta = std::fs::symlink_metadata(&path)
            .map_err(|e| format!("cannot inspect '{}': {e}", path.display()))?;
        if meta.file_type().is_symlink() {
            return Err(format!(
                "import path must not be a symlink: {}",
                path.display()
            ));
        }
        if meta.is_file() {
            discovered.push(path);
            continue;
        }
        if !meta.is_dir() {
            return Err(format!(
                "import path is neither a file nor a directory: {}",
                path.display()
            ));
        }
        let direct_wf = path.join("workflow.json");
        if matches!(std::fs::symlink_metadata(&direct_wf), Ok(m) if m.is_file()) {
            discovered.push(path);
            continue;
        }
        // Legacy directory containing `*/workflow.json` (and/or standalone workflow files).
        let mut entries: Vec<PathBuf> = std::fs::read_dir(&path)
            .map_err(|e| format!("cannot read directory '{}': {e}", path.display()))?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| format!("cannot read directory '{}': {e}", path.display()))?
            .into_iter()
            .map(|e| e.path())
            .collect();
        entries.sort();

        let mut found_in_dir = 0usize;
        for entry in entries {
            let Ok(entry_meta) = std::fs::symlink_metadata(&entry) else {
                continue;
            };
            if entry_meta.file_type().is_symlink() {
                return Err(format!(
                    "import directory contains symlink: {}",
                    entry.display()
                ));
            }
            let is_bundle_dir = entry_meta.is_dir()
                && matches!(
                    std::fs::symlink_metadata(entry.join("workflow.json")),
                    Ok(m) if m.is_file()
                );
            if is_bundle_dir || (entry_meta.is_file() && is_supported_workflow_file(&entry)) {
                discovered.push(entry);
                found_in_dir += 1;
            }
        }
        if found_in_dir == 0 {
            return Err(format!(
                "no workflow files or bundles found in '{}'",
                path.display()
            ));
        }
    }
    Ok(discovered)
}

/// Materialize, validate, and atomically import all discovered workflows into SQLite.
pub(super) fn run_import(
    ctx: &Composition,
    store: &LocalSessionStore,
    inputs: &[PathBuf],
    overwrite: bool,
) -> Result<Vec<WorkflowRecord>, String> {
    let sources = discover_import_sources(&ctx.cwd, inputs)?;
    let catalog = trusted_plugin_catalog_for(ctx);
    let validation_ctx = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let visibility = caller_visibility_for(&ctx.cwd, None);

    let mut admitted_batch: Vec<AdmittedWorkflow> = Vec::with_capacity(sources.len());
    let mut batch_by_id: BTreeMap<String, AdmittedWorkflow> = BTreeMap::new();

    for source_path in &sources {
        let admitted = materialize_bundle_for_db(
            source_path,
            |parent_id| {
                if let Some(parent) = batch_by_id.get(parent_id) {
                    let mut files = BTreeMap::new();
                    files.insert(
                        "workflow.json".into(),
                        parent.definition_json.as_bytes().to_vec(),
                    );
                    for asset in &parent.assets {
                        if asset.kind == AssetKind::File
                            && let Some(bytes) = &asset.content
                        {
                            files.insert(asset.relative_path.clone(), bytes.clone());
                        }
                    }
                    let overlay = AuthoredOverlay::new(files)
                        .map_err(|e| BundleError::Shared(NodeRefError::Source(e.to_string())))?;
                    return BundleSource::overlay(
                        PathBuf::from(format!("/import-batch/{}", parent.id)),
                        overlay,
                    )
                    .map_err(|e| BundleError::Shared(NodeRefError::Source(e.to_string())));
                }
                resolve_db_parent(ctx, store, &visibility, parent_id)
            },
            &validation_ctx,
        )
        .map_err(|e| format!("failed importing '{}': {e}", source_path.display()))?;
        batch_by_id.insert(admitted.id.clone(), admitted.clone());
        admitted_batch.push(admitted);
    }

    let records = with_orphan_claim_retry(&store.store, || {
        import_user_workflows_atomic(&store.store, &admitted_batch, overwrite)
    })
    .map_err(|e| format_catalog_error(&e))?;
    for (admitted, source_path) in admitted_batch.iter().zip(sources.iter()) {
        record_definition_version(store, admitted, "workflow import", Some(source_path))?;
    }
    Ok(records)
}

impl Invocation for Import {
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
            match run_import(ctx, &store, &self.paths, self.overwrite) {
                Ok(records) => {
                    if self.output == "json" {
                        let items: Vec<_> = records
                            .iter()
                            .map(|r| {
                                json!({
                                    "id": r.id,
                                    "digest": r.digest,
                                    "revision": r.revision,
                                })
                            })
                            .collect();
                        println!("{}", json!({"imported": items, "count": items.len()}));
                    } else {
                        for rec in records {
                            println!("{}", rec.id);
                        }
                    }
                    ExitStatus::Success
                }
                Err(err) => {
                    eprintln!("{err}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{WorkflowListFilter, list_visible_workflows};

    fn test_ctx(root: &Path) -> Composition {
        Composition::from_parts(
            Default::default(),
            Default::default(),
            root.into(),
            root.into(),
            root.join("app"),
            root.join("noko"),
        )
    }

    #[test]
    fn import_with_one_valid_and_one_invalid_rolls_back_completely() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let ctx = test_ctx(&root);
        let store = LocalSessionStore::open(&ctx).unwrap();

        let dir = root.join("legacy-dir");
        std::fs::create_dir_all(dir.join("valid-wf")).unwrap();
        std::fs::create_dir_all(dir.join("invalid-wf")).unwrap();
        std::fs::write(
            dir.join("valid-wf/workflow.json"),
            serde_json::json!({
                "id": "valid-wf",
                "nodes": [{"id": "n1", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "n1"}]
            })
            .to_string(),
        )
        .unwrap();
        // Missing steps / invalid workflow
        std::fs::write(
            dir.join("invalid-wf/workflow.json"),
            r#"{"id":"invalid-wf","nodes":[],"steps":[]}"#,
        )
        .unwrap();

        let err = run_import(&ctx, &store, &[dir], false).unwrap_err();
        assert!(
            err.contains("invalid-wf") || err.contains("validation"),
            "unexpected error: {err}"
        );

        let rows = list_visible_workflows(&store.store, &WorkflowListFilter::default()).unwrap();
        assert!(
            rows.is_empty(),
            "failed batch import must insert zero rows, got {}",
            rows.len()
        );
    }

    #[test]
    fn import_rejects_removed_flags() {
        for flag in [
            "--workflow-definition-dir",
            "--session-store",
            "--mutable",
            "--exclude-mutable",
        ] {
            let argv = vec!["a.json".into(), flag.into(), "x".into()];
            assert!(parse(&argv).is_err(), "{flag} must be rejected");
        }
    }
}
