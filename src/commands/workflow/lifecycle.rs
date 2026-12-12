//! DB-backed workflow lifecycle mutations (`update`, `delete`, `activate`, `deactivate`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::{
    PackageScope, delete_user_workflow, set_workflow_active, update_user_workflow,
};
use noko_workflow::validate::ValidationContext;
use serde_json::json;
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition, execution::resolve::caller_visibility_for, session_store::LocalSessionStore,
    },
};

use super::db_helpers::{
    check_removed_flag, format_catalog_error, materialize_path_or_stdin, parse_package_scope,
    record_definition_version, trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Lifecycle {
    action: String,
    id: String,
    source: Option<String>,
    expected_revision: Option<i64>,
    scope: Option<PackageScope>,
    output: String,
}

pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut positional = Vec::new();
    let mut expected_revision = None;
    let mut scope = None;
    let mut output = String::from("text");

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) => positional.push(v),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "expected-revision" if action == "update" => {
                        let rev = value
                            .parse::<i64>()
                            .map_err(|_| UsageError("invalid --expected-revision".into()))?;
                        if rev < 1 {
                            return Err(UsageError("--expected-revision must be >= 1".into()));
                        }
                        expected_revision = Some(rev);
                    }
                    "scope" => scope = parse_package_scope(&value)?,
                    "origin-id" => {
                        // Retained in CLI surface for compatibility; SQLite IDs are unique keys.
                    }
                    "output" if matches!(value.as_str(), "json" | "text") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("invalid option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow mutation arguments".into())),
        }
    }

    let needed = if action == "update" { 2 } else { 1 };
    if positional.len() != needed {
        return Err(UsageError(format!(
            "workflow {action} requires {needed} positional argument(s)"
        )));
    }
    Ok(Box::new(Lifecycle {
        action: action.into(),
        id: positional.remove(0),
        source: positional.pop(),
        expected_revision,
        scope,
        output,
    }))
}

fn sorted_json(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

impl Invocation for Lifecycle {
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
            match self.action.as_str() {
                "update" => {
                    let source = self.source.as_deref().unwrap_or_default();
                    let catalog = trusted_plugin_catalog_for(ctx);
                    let validation_ctx = ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    };
                    let admitted =
                        match materialize_path_or_stdin(ctx, &store, source, None, &validation_ctx)
                        {
                            Ok(admitted) => admitted,
                            Err(err) => {
                                eprintln!("{err}");
                                return ExitStatus::Failure;
                            }
                        };
                    if admitted.id != self.id {
                        eprintln!(
                            "replacement workflow id '{}' does not match target '{}'",
                            admitted.id, self.id
                        );
                        return ExitStatus::Failure;
                    }
                    match with_orphan_claim_retry(&store.store, || {
                        update_user_workflow(&store.store, &admitted, self.expected_revision)
                    }) {
                        Ok(rec) => {
                            let authored_source =
                                self.source.as_deref().filter(|s| *s != "-").map(|s| {
                                    super::db_helpers::resolve_input_path(
                                        &ctx.cwd,
                                        std::path::Path::new(s),
                                    )
                                });
                            if let Err(err) = record_definition_version(
                                &store,
                                &admitted,
                                "workflow update",
                                authored_source.as_deref(),
                            ) {
                                eprintln!("{err}");
                                return ExitStatus::Failure;
                            }
                            if self.output == "json" {
                                println!(
                                    "{}",
                                    sorted_json(json!({
                                        "id": rec.id,
                                        "workflow_id": rec.id,
                                        "digest": rec.digest,
                                        "revision": rec.revision,
                                        "active": rec.active,
                                    }))
                                );
                            } else {
                                println!("{}", rec.id);
                            }
                            ExitStatus::Success
                        }
                        Err(err) => {
                            eprintln!("{}", format_catalog_error(&err));
                            ExitStatus::Failure
                        }
                    }
                }
                "delete" => {
                    match with_orphan_claim_retry(&store.store, || {
                        delete_user_workflow(&store.store, &self.id)
                    }) {
                        Ok(()) => {
                            if self.output == "json" {
                                println!(
                                    "{}",
                                    sorted_json(json!({
                                        "id": self.id,
                                        "workflow_id": self.id,
                                        "deleted": true,
                                    }))
                                );
                            } else {
                                println!("{}", self.id);
                            }
                            ExitStatus::Success
                        }
                        Err(err) => {
                            eprintln!("{}", format_catalog_error(&err));
                            ExitStatus::Failure
                        }
                    }
                }
                "activate" | "deactivate" => {
                    let active = self.action == "activate";
                    let visibility = caller_visibility_for(&ctx.cwd, self.scope);
                    match with_orphan_claim_retry(&store.store, || {
                        set_workflow_active(&store.store, &self.id, active, &visibility)
                    }) {
                        Ok(rec) => {
                            if self.output == "json" {
                                println!(
                                    "{}",
                                    sorted_json(json!({
                                        "id": rec.id,
                                        "workflow_id": rec.id,
                                        "active": rec.active,
                                        "revision": rec.revision,
                                    }))
                                );
                            } else {
                                println!("{}", rec.id);
                            }
                            ExitStatus::Success
                        }
                        Err(err) => {
                            eprintln!("{}", format_catalog_error(&err));
                            ExitStatus::Failure
                        }
                    }
                }
                _ => unreachable!(),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{
        PackageOwner, PackageSyncOperation, RecoveryAuthorityBinding, WorkflowCatalogError,
        admit_workflow, preflight_claim_and_stage_batch, replay_staged_sync_batch,
    };
    use noko_workflow::validate::PluginCatalog;

    #[test]
    fn delete_and_update_package_owned_row_fail_with_ownership_conflict() {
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
        let catalog = PluginCatalog::default();
        let vctx = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let def = json!({
            "id": "pkg-wf",
            "nodes": [{"id": "n1", "kind": "agent"}],
            "steps": [{"id": "s1", "nodeId": "n1"}]
        })
        .to_string();
        let admitted = admit_workflow(&def, "{}", &[], &vctx).unwrap();
        let owner = PackageOwner {
            scope: PackageScope::User,
            store_root: root.join(".noko").to_string_lossy().into_owned(),
            package_name: "demo-pkg".into(),
            package_version: Some("1.0.0".into()),
        };
        let prepared = preflight_claim_and_stage_batch(
            &store.store,
            PackageSyncOperation::Install { overwrite: false },
            &owner,
            &"a".repeat(64),
            std::slice::from_ref(&admitted),
            Some("tx-pkg-1"),
        )
        .unwrap();
        let binding = RecoveryAuthorityBinding {
            target_db_authority_id: prepared.target_db_authority_id.clone(),
            target_db_path: store.database_path().to_path_buf(),
        };
        replay_staged_sync_batch(
            store.database_path(),
            &binding,
            "tx-pkg-1",
            &prepared.intent_digest,
        )
        .unwrap();

        assert!(matches!(
            delete_user_workflow(&store.store, "pkg-wf"),
            Err(WorkflowCatalogError::OwnershipConflict { .. })
        ));
        assert!(matches!(
            update_user_workflow(&store.store, &admitted, None),
            Err(WorkflowCatalogError::OwnershipConflict { .. })
        ));
    }
}
