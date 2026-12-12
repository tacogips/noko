//! Inspect a caller-visible DB workflow (`noko workflow inspect|usage|status`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_store_sqlite::workflows::PackageScope;
use noko_workflow::{
    model::{NodeId, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, ValidationContext, validate_authored_bytes},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, session_store::LocalSessionStore},
};

use super::db_helpers::{
    check_removed_flag, format_issues, load_visible_db_snapshot, parse_package_scope,
    trusted_plugin_catalog_for,
};

struct Inspect {
    reference: String,
    scope: Option<PackageScope>,
    working_dir: Option<PathBuf>,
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
    let patches: BTreeMap<String, Value> = serde_json::from_str(value)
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
    payloads: &mut NodePayloads,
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
    let mut scope = None;
    let mut working_dir = None;
    let mut output = "text".to_owned();
    let mut structure = false;
    let mut executable = false;
    let mut node_patch = None;
    let mut host = None;
    let mut strict_host = false;

    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(value) if reference.is_none() => reference = Some(value),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                if !status && flag == "structure" {
                    structure = true;
                    continue;
                }
                if !status && flag == "executable" {
                    executable = true;
                    continue;
                }
                if flag == "strict-host" {
                    strict_host = true;
                    continue;
                }
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "scope" => scope = parse_package_scope(&value)?,
                    "working-dir" => working_dir = Some(value.into()),
                    "host" => host = Some(value),
                    "node-patch" if !status => node_patch = Some(parse_patches(&value)?),
                    "output" if matches!(value.as_str(), "text" | "json" | "jsonl") => {
                        output = value;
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
            let store = match LocalSessionStore::open(ctx) {
                Ok(store) => store,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            // Honor --working-dir for caller project visibility if provided.
            let mut effective_ctx = ctx.clone();
            if let Some(dir) = &self.working_dir {
                effective_ctx.cwd = ctx.cwd.join(dir);
            }
            let snapshot = match load_visible_db_snapshot(
                &effective_ctx,
                &store,
                &self.reference,
                self.scope,
                self.status,
            ) {
                Ok(snapshot) => snapshot,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };

            let workflow = match validate_authored_bytes(snapshot.record.definition_json.as_bytes())
            {
                Ok(w) => w,
                Err(issues) => {
                    eprintln!("{}", format_issues(&issues));
                    return ExitStatus::Failure;
                }
            };
            let mut payloads = NodePayloads::new();
            match serde_json::from_str::<Value>(&snapshot.record.payloads_json) {
                Ok(Value::Object(map)) => {
                    for (k, v) in map {
                        match NodeId::new(&k) {
                            Ok(id) => {
                                payloads.insert(id, v);
                            }
                            Err(err) => {
                                eprintln!("{err}");
                                return ExitStatus::Failure;
                            }
                        }
                    }
                }
                Ok(_) => {
                    eprintln!("payloads_json must be a JSON object");
                    return ExitStatus::Failure;
                }
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            }

            if let Some(patches) = &self.node_patch
                && let Err(error) = patch_payloads(patches, &mut payloads)
            {
                eprintln!("{error}");
                return ExitStatus::Failure;
            }
            if self.executable || self.host.is_some() || self.strict_host {
                let definition = match WorkflowDefinition::materialize(workflow.clone()) {
                    Ok(definition) => definition,
                    Err(error) => {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                };
                if let Err(error) = super::validate::check_host(
                    &definition,
                    &payloads,
                    self.host.as_deref(),
                    self.strict_host,
                    &ctx.env,
                ) {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
                if self.executable {
                    let catalog = trusted_plugin_catalog_for(ctx);
                    let context = ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    };
                    if let Err(issues) =
                        DefaultValidator.validate_with_payloads(definition, &payloads, &context)
                    {
                        for issue in issues {
                            eprintln!("{}: {} ({})", issue.path, issue.message, issue.code);
                        }
                        return ExitStatus::Failure;
                    }
                }
            }

            let rec = &snapshot.record;
            let mut result = if self.status {
                json!({
                    "id": rec.id,
                    "name": rec.id,
                    "active": rec.active,
                    "sourceKind": rec.source_kind.as_str(),
                    "sourceScope": rec.source_scope.map(PackageScope::as_str),
                    "sourcePackage": rec.source_package,
                    "revision": rec.revision,
                    "digest": rec.digest,
                })
            } else if self.structure {
                json!({"id": workflow.id, "nodes": workflow.nodes, "steps": workflow.steps})
            } else if self.node_patch.is_some() {
                json!({"workflow": workflow, "nodePayloads": payloads})
            } else {
                json!(workflow)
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
