//! DB-backed workflow version history and restore (`noko workflow versions|version|restore`, D39).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_graphql::definition::sqlite::SqliteDefinitionStore;
use noko_registry::definition::{
    Document,
    service::{DefinitionLifecycleStore, DefinitionService},
};
use noko_store_sqlite::workflows::{admit_workflow, update_user_workflow};
use noko_workflow::validate::ValidationContext;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};

use super::db_helpers::{
    check_removed_flag, format_catalog_error, load_visible_db_snapshot, require_user_owned,
    trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Versions {
    action: String,
    args: Vec<String>,
    output: String,
    yes: bool,
    limit: usize,
    before: Option<String>,
}

pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut args = Vec::new();
    let mut output = "text".to_string();
    let mut yes = false;
    let mut limit = 100;
    let mut before = None;

    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(v) => args.push(v),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "yes" && action == "restore" {
                    yes = true;
                    continue;
                }
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "before-snapshot" if action == "versions" => before = Some(value),
                    "limit" if action == "versions" => {
                        limit = value
                            .parse::<usize>()
                            .map_err(|_| UsageError("invalid limit".into()))?;
                        if !(1..=1000).contains(&limit) {
                            return Err(UsageError("invalid limit".into()));
                        }
                    }
                    "output" if matches!(value.as_str(), "json" | "text") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid version arguments".into())),
        }
    }

    let required = match action {
        "versions" => 1,
        "show" | "restore" => 2,
        "diff" => 3,
        _ => return Err(UsageError("invalid version command".into())),
    };
    if args.len() != required {
        return Err(UsageError(format!(
            "expected {required} positional argument(s)"
        )));
    }
    Ok(Box::new(Versions {
        action: action.into(),
        args,
        output,
        yes,
        limit,
        before,
    }))
}

impl Invocation for Versions {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let mut error_status = ExitStatus::Failure;
            let result = (|| -> Result<Value, String> {
                let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
                let snapshot = load_visible_db_snapshot(ctx, &store, &self.args[0], None, true)?;

                let adapter = |expected_revision| SqliteDefinitionStore {
                    store: store.store.clone(),
                    name: snapshot.record.id.clone(),
                    actor: "cli".into(),
                    expected_revision,
                    history_retention: None,
                    result_revision: None,
                };
                let state = adapter(None)
                    .load_state()
                    .map_err(|e| format!("{e:?}"))?
                    .ok_or_else(|| {
                        format!(
                            "no version history recorded for workflow '{}'",
                            snapshot.record.id
                        )
                    })?;

                match self.action.as_str() {
                    "versions" => {
                        let mut revisions: Vec<_> = state.snapshot.history.iter().rev().collect();
                        if let Some(cursor) = self.before.as_deref() {
                            if cursor.is_empty()
                                || cursor.contains('/')
                                || cursor.contains('\\')
                                || cursor.contains("..")
                            {
                                return Err(format!("invalid snapshot cursor '{cursor}'"));
                            }
                            let Some(pos) = revisions.iter().position(|r| r.id == cursor) else {
                                error_status = ExitStatus::Usage;
                                return Err(format!(
                                    "SNAPSHOT_NOT_FOUND: unknown snapshot cursor '{cursor}'"
                                ));
                            };
                            revisions = revisions.into_iter().skip(pos + 1).collect();
                        }
                        let items: Vec<Value> = revisions
                            .into_iter()
                            .take(self.limit)
                            .map(|r| {
                                json!({
                                    "id": r.id,
                                    "snapshotId": r.id,
                                    "current": r.id == state.snapshot.current.id,
                                })
                            })
                            .collect();
                        Ok(Value::Array(items))
                    }
                    "show" => {
                        let version_id = &self.args[1];
                        let rev = state
                            .snapshot
                            .history
                            .iter()
                            .find(|r| r.id == *version_id)
                            .ok_or_else(|| format!("unknown version '{version_id}'"))?;
                        Ok(json!({
                            "id": rev.id,
                            "snapshotId": rev.id,
                            "document": rev.document,
                        }))
                    }
                    "diff" => {
                        let a_id = &self.args[1];
                        let b_id = &self.args[2];
                        let a = state
                            .snapshot
                            .history
                            .iter()
                            .find(|r| r.id == *a_id)
                            .ok_or_else(|| format!("unknown version '{a_id}'"))?;
                        let b = state
                            .snapshot
                            .history
                            .iter()
                            .find(|r| r.id == *b_id)
                            .ok_or_else(|| format!("unknown version '{b_id}'"))?;
                        Ok(json!({
                            "from": a.id,
                            "to": b.id,
                            "equal": a.document == b.document,
                        }))
                    }
                    "restore" => {
                        if !self.yes {
                            return Err("restore requires --yes".into());
                        }
                        require_user_owned(&snapshot.record)
                            .map_err(|e| format_catalog_error(&e))?;

                        let target_version = &self.args[1];
                        let target_rev = state
                            .snapshot
                            .history
                            .iter()
                            .find(|r| r.id == *target_version)
                            .ok_or_else(|| format!("unknown version '{target_version}'"))?;
                        let doc: Document = serde_json::from_value(target_rev.document.clone())
                            .map_err(|e| e.to_string())?;
                        let raw_def = serde_json::to_string(&doc.runtime.workflow)
                            .map_err(|e| e.to_string())?;
                        let raw_payloads = serde_json::to_string(&doc.runtime.node_payloads)
                            .map_err(|e| e.to_string())?;
                        let catalog = trusted_plugin_catalog_for(ctx);
                        let vctx = ValidationContext {
                            catalog: &catalog,
                            actions: &[],
                        };
                        let admitted =
                            admit_workflow(&raw_def, &raw_payloads, &snapshot.assets, &vctx)
                                .map_err(|e| format_catalog_error(&e))?;

                        let updated = with_orphan_claim_retry(&store.store, || {
                            update_user_workflow(&store.store, &admitted, None)
                        })
                        .map_err(|e| format_catalog_error(&e))?;

                        let generation =
                            i64::try_from(state.generation).map_err(|e| e.to_string())?;
                        let service = DefinitionService::new(adapter(Some(generation)));
                        let restored = service
                            .restore(&state.snapshot.current.id, "CLI restore", target_version)
                            .map_err(|e| format!("{e:?}"))?;

                        Ok(json!({
                            "id": updated.id,
                            "workflow_id": updated.id,
                            "revision": updated.revision,
                            "digest": updated.digest,
                            "version": restored.current.id,
                        }))
                    }
                    _ => unreachable!(),
                }
            })();

            match result {
                Ok(mut v) => {
                    v.sort_all_objects();
                    if self.output == "json" {
                        if self.action == "versions" {
                            println!("{}", json!({"snapshots": v}));
                        } else {
                            println!("{v}");
                        }
                    } else {
                        println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
                    }
                    ExitStatus::Success
                }
                Err(e) => {
                    eprintln!("{e}");
                    error_status
                }
            }
        })
    }
}
