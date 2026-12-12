//! Atomic consolidation through the registry coordinator.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_registry::{
    activation::ActivationRecord,
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{DeactivateConsolidation, DeleteConsolidation},
    mutable::MutableRegistry,
    service::RegistryService,
};
use std::{collections::HashMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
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
            let result = (|| -> Result<_, String> {
                let path = ctx.cwd.join(&self.replacement);
                let bytes = std::fs::read(path.join("workflow.json")).map_err(|e| e.to_string())?;
                let workflow = noko_workflow::validate::validate_authored_bytes(&bytes)
                    .map_err(|issues| format!("invalid replacement: {issues:?}"))?;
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
                let service = RegistryService::with_catalog(registry, catalog);
                let queries: Vec<_> = self
                    .sources
                    .iter()
                    .map(|name| WorkflowQuery {
                        scope: WorkflowScope::Auto,
                        name: name.clone(),
                        origin_id: self.origins.get(name).cloned(),
                        include_deactivated: false,
                    })
                    .collect();
                if self.origins.keys().any(|key| !self.sources.contains(key)) {
                    return Err("source-origin does not match a source".into());
                }
                let id = workflow.id.as_str();
                if self.retire == "delete" {
                    service.consolidate_delete(DeleteConsolidation {
                        sources: &queries,
                        replacement_id: id,
                        replacement: &path,
                        replacement_activation: None,
                    })
                } else {
                    service.consolidate(DeactivateConsolidation {
                        sources: &queries,
                        replacement_id: id,
                        replacement: &path,
                        replacement_activation: None,
                        source_deactivation: ActivationRecord {
                            reason: "CLI consolidation".into(),
                        },
                    })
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
