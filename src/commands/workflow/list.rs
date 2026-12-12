//! List caller-visible workflows from SQLite (`noko workflow list`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::{
    PackageScope, WorkflowListFilter, WorkflowSourceKind, list_visible_workflows,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition, execution::resolve::caller_visibility_for, session_store::LocalSessionStore,
    },
};

use super::db_helpers::{check_removed_flag, parse_package_scope};

struct List {
    query: Option<String>,
    source: Option<WorkflowSourceKind>,
    package: Option<String>,
    scope: Option<PackageScope>,
    activation: Option<bool>,
    description: Option<String>,
    output: String,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut args = List {
        query: None,
        source: None,
        package: None,
        scope: None,
        activation: None,
        description: None,
        output: "text".into(),
    };

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) if args.query.is_none() => args.query = Some(v),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "source" => {
                        args.source = match value.as_str() {
                            "user" => Some(WorkflowSourceKind::User),
                            "package" => Some(WorkflowSourceKind::Package),
                            _ => {
                                return Err(UsageError(
                                    "invalid --source (expected user|package)".into(),
                                ));
                            }
                        };
                    }
                    "package" => args.package = Some(value),
                    "scope" => args.scope = parse_package_scope(&value)?,
                    "output" if matches!(value.as_str(), "text" | "json" | "jsonl" | "table") => {
                        args.output = value;
                    }
                    "output" => return Err(UsageError("invalid output format".into())),
                    "activation" => {
                        args.activation = match value.as_str() {
                            "active" => Some(true),
                            "deactivated" => Some(false),
                            _ => {
                                return Err(UsageError(
                                    "invalid --activation (expected active|deactivated)".into(),
                                ));
                            }
                        };
                    }
                    "description" => args.description = Some(value),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow list arguments".into())),
        }
    }

    Ok(Box::new(args))
}

impl Invocation for List {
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
            let filter = WorkflowListFilter {
                visibility: caller_visibility_for(&ctx.cwd, self.scope),
                source_kind: self.source,
                package_name: self.package,
                active: self.activation,
                query: self.query,
            };
            let records = match list_visible_workflows(&store.store, &filter) {
                Ok(records) => records,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            let items: Vec<Value> = records
                .into_iter()
                .filter(|rec| {
                    self.description.as_ref().is_none_or(|needle| {
                        serde_json::from_str::<Value>(&rec.definition_json)
                            .ok()
                            .and_then(|v| v.get("description")?.as_str().map(str::to_owned))
                            .is_some_and(|desc| desc.contains(needle))
                    })
                })
                .map(|rec| {
                    let scope_label = rec.source_scope.map_or("user", PackageScope::as_str);
                    let mut item = json!({
                        "id": rec.id,
                        "name": rec.id,
                        "digest": rec.digest,
                        "source": rec.source_kind.as_str(),
                        "sourceKind": rec.source_kind.as_str(),
                        "scope": scope_label,
                        "sourceScope": rec.source_scope.map(PackageScope::as_str),
                        "sourceStoreRoot": rec.source_store_root,
                        "package": rec.source_package,
                        "sourcePackage": rec.source_package,
                        "active": rec.active,
                        "revision": rec.revision,
                        "updatedAt": rec.updated_at,
                    });
                    item.sort_all_objects();
                    item
                })
                .collect();

            if self.output == "json" {
                println!("{}", json!({"workflows": items}));
            } else if self.output == "jsonl" {
                for item in items {
                    println!("{item}");
                }
            } else if self.output == "table" {
                println!("NAME\tID\tSOURCE\tSCOPE\tACTIVE");
                for item in items {
                    println!(
                        "{}\t{}\t{}\t{}\t{}",
                        item["name"].as_str().unwrap_or_default(),
                        item["id"].as_str().unwrap_or_default(),
                        item["sourceKind"].as_str().unwrap_or_default(),
                        item["scope"].as_str().unwrap_or_default(),
                        item["active"]
                    );
                }
            } else {
                for item in items {
                    println!("{}", item["id"].as_str().unwrap_or_default());
                }
            }
            ExitStatus::Success
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_rejects_removed_flags() {
        for flag in [
            "--exclude-mutable",
            "--workflow-definition-dir",
            "--session-store",
            "--mutable",
        ] {
            let argv = vec![flag.into()];
            assert!(parse(&argv).is_err(), "{flag} must be rejected");
        }
    }
}
