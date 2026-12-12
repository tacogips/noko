//! List locally discoverable workflows.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_registry::{
    catalog::{Catalog, CatalogScope, CatalogSource, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct List {
    query: Option<String>,
    scope: String,
    output: String,
    activation: Option<String>,
    provenance: Option<String>,
    exclude_mutable: bool,
    description: Option<String>,
}
pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut args = List {
        query: None,
        scope: "auto".into(),
        output: "text".into(),
        activation: None,
        provenance: None,
        exclude_mutable: false,
        description: None,
    };
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) if args.query.is_none() => args.query = Some(v),
            Token::LongFlag(flag) if flag == "exclude-mutable" => args.exclude_mutable = true,
            Token::LongFlag(flag) => {
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "scope" if matches!(value.as_str(), "auto" | "project" | "user") => {
                        args.scope = value
                    }
                    "output" if matches!(value.as_str(), "text" | "json" | "jsonl" | "table") => {
                        args.output = value
                    }
                    "activation" if matches!(value.as_str(), "active" | "deactivated") => {
                        args.activation = Some(value)
                    }
                    "provenance" if matches!(value.as_str(), "mutable" | "immutable") => {
                        args.provenance = Some(value)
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
            let home = ctx.app_root.join("workflows");
            let registry =
                MutableRegistry::new(home.join("temporary-workflows"), ctx.app_root.join("tmp"));
            let catalog = crate::composition::parents::with_installed_parents(
                Catalog::new(ctx.cwd.clone(), home, registry),
                &ctx.app_root,
                &ctx.cwd,
            );
            let entries = match catalog.list() {
                Ok(entries) => entries,
                Err(e) => {
                    eprintln!("{e}");
                    return ExitStatus::Failure;
                }
            };
            let mut items: Vec<_> = entries.into_iter().filter(|e| {
                self.query.as_ref().is_none_or(|q| e.candidate.workflow_name.contains(q))
                    && match self.scope.as_str() { "project" => e.scope == CatalogScope::Project, "user" => e.scope == CatalogScope::User, _ => true }
                    && self.activation.as_ref().is_none_or(|v| e.candidate.active == (v == "active"))
                    && self.provenance.as_ref().is_none_or(|v| e.mutable == (v == "mutable"))
                    && !(self.exclude_mutable && e.source == CatalogSource::Mutable)
                    && self.description.as_ref().is_none_or(|needle| {
                        let query = WorkflowQuery { name: e.candidate.workflow_name.clone(), scope: WorkflowScope::Auto, origin_id: Some(e.candidate.origin_id.clone()), include_deactivated: true };
                        catalog.load_resolved(&query).ok().and_then(|(_, bundle)| bundle.workflow.description).is_some_and(|description| description.contains(needle))
                    })
            }).map(|e| serde_json::json!({"id":e.workflow_id,"name":e.candidate.workflow_name,"originId":e.candidate.origin_id,"active":e.candidate.active,"mutable":e.mutable,"scope":e.scope,"source":e.source})).collect();
            for item in &mut items {
                item.sort_all_objects();
            }
            if self.output == "json" {
                println!("{}", serde_json::json!({"workflows": items}));
            } else if self.output == "jsonl" {
                for item in items {
                    println!("{item}");
                }
            } else if self.output == "table" {
                println!("NAME\tID\tSCOPE\tACTIVE");
                for item in items {
                    println!(
                        "{}\t{}\t{}\t{}",
                        item["name"].as_str().unwrap_or_default(),
                        item["id"].as_str().unwrap_or_default(),
                        item["scope"].as_str().unwrap_or_default(),
                        item["active"]
                    );
                }
            } else {
                for item in items {
                    println!("{}", item["name"].as_str().unwrap_or_default());
                }
            }
            ExitStatus::Success
        })
    }
}
