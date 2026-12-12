//! Atomic SQLite workflow consolidation (`noko workflow consolidate`, D39).
#![forbid(unsafe_code)]

use std::{collections::HashMap, future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::{
    WorkflowCatalogError,
    claims::{
        delete_user_workflow_in_tx, ensure_user_writable_in_tx, register_user_workflow_in_tx,
        set_workflow_active_in_tx,
    },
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
    check_removed_flag, format_catalog_error, materialize_path_or_stdin,
    trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Consolidate {
    sources: Vec<String>,
    origins: HashMap<String, String>,
    replacement: String,
    retire: String,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut sources = Vec::new();
    let mut origins = HashMap::new();
    let mut replacement = None;
    let mut retire = None;
    let mut output = "text".to_string();

    while let Some(token) = scan.next_token() {
        let Token::LongFlag(flag) = token else {
            return Err(UsageError("invalid consolidate arguments".into()));
        };
        check_removed_flag(&flag)?;
        let value = scan
            .consume_value(true)
            .map_err(|e| UsageError(e.to_string()))?;
        match flag.as_str() {
            "source" => sources.push(value),
            "source-origin" => {
                let (name, origin) = value.split_once('=').ok_or_else(|| {
                    UsageError("source-origin requires WORKFLOW_ID=ORIGIN_ID".into())
                })?;
                if name.is_empty()
                    || origin.is_empty()
                    || origins.insert(name.to_owned(), origin.to_owned()).is_some()
                {
                    return Err(UsageError("invalid duplicate source-origin".into()));
                }
            }
            "replacement" => replacement = Some(value),
            "retire" if matches!(value.as_str(), "delete" | "deactivate") => retire = Some(value),
            "output" if matches!(value.as_str(), "json" | "text") => output = value,
            _ => return Err(UsageError(format!("invalid option --{flag}"))),
        }
    }
    if sources.len() < 2 {
        return Err(UsageError("at least two sources are required".into()));
    }
    Ok(Box::new(Consolidate {
        sources,
        origins,
        replacement: replacement.ok_or_else(|| UsageError("replacement is required".into()))?,
        retire: retire.ok_or_else(|| UsageError("retire is required".into()))?,
        output,
    }))
}

impl Invocation for Consolidate {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.origins.keys().any(|key| !self.sources.contains(key)) {
                eprintln!("source-origin does not match a source");
                return ExitStatus::Failure;
            }
            let store = match LocalSessionStore::open(ctx) {
                Ok(store) => store,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let catalog = trusted_plugin_catalog_for(ctx);
            let validation_ctx = ValidationContext {
                catalog: &catalog,
                actions: &[],
            };
            let admitted = match materialize_path_or_stdin(
                ctx,
                &store,
                &self.replacement,
                None,
                &validation_ctx,
            ) {
                Ok(admitted) => admitted,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let visibility = caller_visibility_for(&ctx.cwd, None);

            let result = with_orphan_claim_retry(&store.store, || {
                let mut err_slot: Option<WorkflowCatalogError> = None;
                let tx_res = store.store.immediate_transaction(|tx| {
                    let inner = (|| -> Result<noko_store_sqlite::workflows::WorkflowRecord, WorkflowCatalogError> {
                        // Verify all sources exist and are user-writable before mutating.
                        for src in &self.sources {
                            let existing = ensure_user_writable_in_tx(tx, src)?;
                            if existing.is_none() {
                                return Err(WorkflowCatalogError::NotFound { id: src.clone() });
                            }
                        }
                        let replacement_rec = register_user_workflow_in_tx(tx, &admitted, true)?;
                        for src in &self.sources {
                            if src == &replacement_rec.id {
                                continue;
                            }
                            if self.retire == "delete" {
                                delete_user_workflow_in_tx(tx, src)?;
                            } else {
                                set_workflow_active_in_tx(tx, src, false, &visibility)?;
                            }
                        }
                        Ok(replacement_rec)
                    })();
                    match inner {
                        Ok(rec) => Ok(rec),
                        Err(err) => {
                            err_slot = Some(err);
                            Err(noko_session::StoreError::Backend(
                                "consolidation transaction aborted".into(),
                            ))
                        }
                    }
                });
                match tx_res {
                    Ok(rec) => Ok(rec),
                    Err(store_err) => {
                        Err(err_slot.unwrap_or(WorkflowCatalogError::Store(store_err)))
                    }
                }
            });

            match result {
                Ok(rec) => {
                    if self.output == "json" {
                        println!(
                            "{}",
                            json!({
                                "id": rec.id,
                                "workflow_id": rec.id,
                                "digest": rec.digest,
                                "revision": rec.revision,
                                "retired": self.sources,
                                "retireMode": self.retire,
                            })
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
        })
    }
}
