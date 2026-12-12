//! Inspect a resolved local workflow.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, execution::resolve},
};
use noko_cliargs::{Scanner, Token};
use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Inspect {
    reference: String,
    scope: WorkflowScope,
    working_dir: Option<PathBuf>,
    definition_dir: Option<PathBuf>,
    output: String,
    status: bool,
    structure: bool,
    executable: bool,
    node_patch: Option<BTreeMap<String, noko_workflow::instance::NodePatch>>,
    host: Option<String>,
    strict_host: bool,
}

pub(super) fn parse_patches(
    value: &str,
) -> Result<BTreeMap<String, noko_workflow::instance::NodePatch>, UsageError> {
    let patches: BTreeMap<String, serde_json::Value> = serde_json::from_str(value)
        .map_err(|error| UsageError(format!("invalid node patch: {error}")))?;
    patches
        .into_iter()
        .map(|(id, patch)| {
            noko_workflow::instance::NodePatch::decode(patch)
                .map(|patch| (id, patch))
                .map_err(|error| UsageError(error.to_string()))
        })
        .collect()
}

pub(super) fn patch_payloads(
    patches: &BTreeMap<String, noko_workflow::instance::NodePatch>,
    payloads: &mut noko_workflow::validate::NodePayloads,
) -> Result<(), String> {
    let source = payloads
        .iter()
        .map(|(id, payload)| (id.as_str().to_owned(), payload.clone()))
        .collect();
    let patched = noko_workflow::instance::apply_node_patches(patches, &source)
        .map_err(|error| error.to_string())?;
    for (id, payload) in payloads {
        if let Some(updated) = patched.get(id.as_str()) {
            *payload = updated.clone();
        }
    }
    Ok(())
}
pub(super) fn parse(argv: &[String], status: bool) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut reference = None;
    let mut scope = WorkflowScope::Auto;
    let mut working_dir = None;
    let mut definition_dir = None;
    let mut output = "text".to_owned();
    let mut structure = false;
    let mut executable = false;
    let mut node_patch = None;
    let mut host = None;
    let mut strict_host = false;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) if reference.is_none() => reference = Some(value),
            Token::LongFlag(flag) if !status && flag == "structure" => structure = true,
            Token::LongFlag(flag) if !status && flag == "executable" => executable = true,
            Token::LongFlag(flag) if flag == "strict-host" => strict_host = true,
            Token::LongFlag(flag) => {
                let value = scanner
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
                    "working-dir" => working_dir = Some(value.into()),
                    "workflow-definition-dir" => definition_dir = Some(value.into()),
                    "host" => host = Some(value),
                    "node-patch" if !status => node_patch = Some(parse_patches(&value)?),
                    "output" if matches!(value.as_str(), "text" | "json" | "jsonl") => {
                        output = value
                    }
                    "output" => return Err(UsageError("invalid output format".into())),
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow inspection arguments".into())),
        }
    }
    Ok(Box::new(Inspect {
        reference: reference.ok_or_else(|| UsageError("missing workflow reference".into()))?,
        scope,
        working_dir,
        definition_dir,
        output,
        status,
        structure,
        executable,
        node_patch,
        host,
        strict_host,
    }))
}
impl Invocation for Inspect {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let cwd = self
                .working_dir
                .as_ref()
                .map_or_else(|| ctx.cwd.clone(), |dir| ctx.cwd.join(dir));
            let reference =
                resolve::classify(&self.reference, self.definition_dir.as_deref(), &cwd);
            let selected = match resolve::resolve(reference, &cwd, &ctx.app_root, self.scope) {
                Ok(selected) => selected,
                Err(e) => {
                    eprintln!("{e}");
                    return ExitStatus::Failure;
                }
            };
            let query = WorkflowQuery {
                name: selected.name,
                scope: WorkflowScope::Auto,
                origin_id: Some(selected.origin),
                include_deactivated: false,
            };
            let (entry, mut bundle) = match selected.catalog.load_resolved(&query) {
                Ok(bundle) => bundle,
                Err(e) => {
                    eprintln!("{e}");
                    return ExitStatus::Failure;
                }
            };
            if let Some(patches) = &self.node_patch
                && let Err(error) = patch_payloads(patches, &mut bundle.node_payloads)
            {
                eprintln!("{error}");
                return ExitStatus::Failure;
            }
            if self.executable || self.host.is_some() || self.strict_host {
                let definition = match noko_workflow::model::WorkflowDefinition::materialize(
                    bundle.workflow.clone(),
                ) {
                    Ok(definition) => definition,
                    Err(error) => {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                };
                if let Err(error) = super::validate::check_host(
                    &definition,
                    &bundle.node_payloads,
                    self.host.as_deref(),
                    self.strict_host,
                    &ctx.env,
                ) {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
                if self.executable {
                    let allowed = noko_server::builtin_execution::LOCAL_DATA_BUILTINS
                        .iter()
                        .filter_map(|id| noko_workflow::model::PluginId::new(*id).ok())
                        .collect();
                    let catalog = noko_workflow::validate::PluginCatalog { allowed };
                    let context = noko_workflow::validate::ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    };
                    if let Err(issues) = noko_workflow::validate::DefaultValidator
                        .validate_with_payloads(definition, &bundle.node_payloads, &context)
                    {
                        for issue in issues {
                            eprintln!("{}: {} ({})", issue.path, issue.message, issue.code);
                        }
                        return ExitStatus::Failure;
                    }
                }
            }
            let mut result = if self.status {
                serde_json::json!({"id":entry.workflow_id,"name":entry.candidate.workflow_name,"active":entry.candidate.active,"originId":entry.candidate.origin_id})
            } else if self.structure {
                serde_json::json!({"id": bundle.workflow.id, "nodes": bundle.workflow.nodes, "steps": bundle.workflow.steps})
            } else if self.node_patch.is_some() {
                serde_json::json!({"workflow": bundle.workflow, "nodePayloads": bundle.node_payloads})
            } else {
                serde_json::json!(bundle.workflow)
            };
            result.sort_all_objects();
            if self.output == "json" || self.output == "jsonl" {
                println!("{result}");
            } else {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&result).unwrap_or_default()
                );
            }
            ExitStatus::Success
        })
    }
}
