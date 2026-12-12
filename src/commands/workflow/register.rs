//! Register a user-owned workflow in SQLite (`noko workflow register`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::register_user_workflow;
use noko_workflow::validate::ValidationContext;
use serde_json::json;
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};

use super::db_helpers::{
    check_removed_flag, format_catalog_error, materialize_path_or_stdin, record_definition_version,
    trusted_plugin_catalog_for, with_orphan_claim_retry,
};

struct Register {
    source: String,
    id: Option<String>,
    overwrite: bool,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut source = None;
    let mut id = None;
    let mut overwrite = false;
    let mut output = "text".to_owned();

    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) if source.is_none() => source = Some(value),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if flag == "overwrite" {
                    overwrite = true;
                    continue;
                }
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "id" => id = Some(value),
                    "output" if matches!(value.as_str(), "text" | "json") => output = value,
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow register arguments".into())),
        }
    }

    Ok(Box::new(Register {
        source: source.ok_or_else(|| UsageError("missing workflow path".into()))?,
        id,
        overwrite,
        output,
    }))
}

impl Invocation for Register {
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
            let catalog = trusted_plugin_catalog_for(ctx);
            let validation_ctx = ValidationContext {
                catalog: &catalog,
                actions: &[],
            };
            let admitted = match materialize_path_or_stdin(
                ctx,
                &store,
                &self.source,
                self.id.as_deref(),
                &validation_ctx,
            ) {
                Ok(admitted) => admitted,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let result = with_orphan_claim_retry(&store.store, || {
                register_user_workflow(&store.store, &admitted, self.overwrite)
            });
            match result {
                Ok(record) => {
                    let authored_source = (self.source != "-").then(|| {
                        super::db_helpers::resolve_input_path(
                            &ctx.cwd,
                            std::path::Path::new(&self.source),
                        )
                    });
                    if let Err(err) = record_definition_version(
                        &store,
                        &admitted,
                        "workflow register",
                        authored_source.as_deref(),
                    ) {
                        eprintln!("{err}");
                        return ExitStatus::Failure;
                    }
                    if self.output == "json" {
                        println!(
                            "{}",
                            json!({
                                "id": record.id,
                                "workflow_id": record.id,
                                "digest": record.digest,
                                "revision": record.revision,
                            })
                        );
                    } else {
                        println!("{}", record.id);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn register_rejects_mutable_and_removed_flags() {
        for flag in [
            "--mutable",
            "--workflow-definition-dir",
            "--session-store",
            "--exclude-mutable",
        ] {
            let argv = vec!["workflow.json".into(), flag.into()];
            assert!(parse(&argv).is_err(), "{flag} must be rejected");
        }
    }
}
