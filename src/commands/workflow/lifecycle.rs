//! Journaled mutations of registered mutable workflows.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_registry::{
    activation::ActivationRecord,
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
    service::RegistryService,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Lifecycle {
    action: String,
    name: String,
    source: Option<String>,
    scope: WorkflowScope,
    origin: Option<String>,
    output: String,
}
pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut positional = Vec::new();
    let mut scope = WorkflowScope::Auto;
    let mut origin = None;
    let mut output = String::from("text");
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(v) => positional.push(v),
            Token::LongFlag(flag) => {
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "scope" => {
                        scope = match value.as_str() {
                            "auto" => WorkflowScope::Auto,
                            "project" => WorkflowScope::Project,
                            "user" => WorkflowScope::User,
                            _ => return Err(UsageError("invalid scope".into())),
                        }
                    }
                    "origin-id" => origin = Some(value),
                    "output" if matches!(value.as_str(), "json" | "text") => output = value,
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
        name: positional.remove(0),
        source: positional.pop(),
        scope,
        origin,
        output,
    }))
}
impl Invocation for Lifecycle {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let home = ctx.app_root.join("workflows");
            let registry = MutableRegistry::with_history_home(
                home.join("temporary-workflows"),
                ctx.app_root.join("tmp"),
                ctx.app_root.clone(),
            );
            let catalog = crate::composition::parents::with_installed_parents(
                Catalog::new(ctx.cwd.clone(), home, registry.clone()),
                &ctx.app_root,
                &ctx.cwd,
            );
            let service = RegistryService::with_catalog(registry.clone(), catalog);
            let query = WorkflowQuery {
                name: self.name.clone(),
                scope: self.scope,
                origin_id: self.origin.clone(),
                include_deactivated: self.action == "activate",
            };
            let result = (|| -> Result<_, String> {
                let entry = service.resolve(&query).map_err(|e| e.to_string())?;
                let query = WorkflowQuery {
                    name: entry.workflow_id.clone(),
                    scope: WorkflowScope::User,
                    origin_id: Some(entry.candidate.origin_id.clone()),
                    include_deactivated: self.action == "activate",
                };
                let bundle = registry
                    .open(&entry.workflow_id, &|_| true)
                    .map_err(|e| e.to_string())?;
                let revision = &bundle.definition_revision;
                match self.action.as_str() {
                    "update" => service.update(
                        &query,
                        revision,
                        &ctx.cwd.join(self.source.as_deref().unwrap_or_default()),
                        &|_| true,
                    ),
                    "delete" => service.delete_for_origin(&query, revision),
                    "activate" | "deactivate" => service.set_activation_for_origin(
                        &query,
                        revision,
                        entry.candidate.active,
                        if self.action == "deactivate" {
                            Some(ActivationRecord {
                                reason: "CLI deactivation".into(),
                            })
                        } else {
                            None
                        },
                    ),
                    _ => unreachable!(),
                }
                .map_err(|e| e.to_string())
            })();
            match result {
                Ok(value) => {
                    if self.output == "json" {
                        let mut output = serde_json::json!(value);
                        output.sort_all_objects();
                        println!("{output}");
                    } else {
                        println!("{}", value.workflow_id.as_str());
                    }
                    ExitStatus::Success
                }
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
