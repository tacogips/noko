//! Validate workflow definitions and report authored diagnostics.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{Composition, execution::resolve},
};
use noko_cliargs::{Scanner, Token};
use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Validate {
    reference: String,
    working_dir: Option<PathBuf>,
    definition_dir: Option<PathBuf>,
    output: String,
    scope: WorkflowScope,
    executable: bool,
    node_patch: Option<BTreeMap<String, noko_workflow::instance::NodePatch>>,
    host: Option<String>,
    strict_host: bool,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut reference = None;
    let mut working_dir = None;
    let mut definition_dir = None;
    let mut output = None;
    let mut scope = WorkflowScope::Auto;
    let mut executable = false;
    let mut node_patch = None;
    let mut host = None;
    let mut strict_host = false;
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) if reference.is_none() => reference = Some(value),
            Token::LongFlag(flag) if flag == "executable" => executable = true,
            Token::LongFlag(flag) if flag == "strict-host" => strict_host = true,
            Token::LongFlag(flag) if flag == "structure" => {}
            Token::LongFlag(flag) => {
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "scope" => {
                        scope = match value.as_str() {
                            "auto" => WorkflowScope::Auto,
                            "user" => WorkflowScope::User,
                            "project" => WorkflowScope::Project,
                            _ => return Err(UsageError("invalid scope".into())),
                        }
                    }
                    "working-dir" if working_dir.is_none() => working_dir = Some(value.into()),
                    "workflow-definition-dir" if definition_dir.is_none() => {
                        definition_dir = Some(value.into())
                    }
                    "host" => host = Some(value),
                    "node-patch" => node_patch = Some(super::inspect::parse_patches(&value)?),
                    "output"
                        if output.is_none()
                            && matches!(value.as_str(), "text" | "json" | "jsonl") =>
                    {
                        output = Some(value)
                    }
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow validation arguments".into())),
        }
    }
    Ok(Box::new(Validate {
        reference: reference.ok_or_else(|| UsageError("missing workflow reference".into()))?,
        working_dir,
        definition_dir,
        output: output.unwrap_or_else(|| "text".into()),
        scope,
        executable,
        node_patch,
        host,
        strict_host,
    }))
}

impl Invocation for Validate {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let cwd = self
                .working_dir
                .as_ref()
                .map_or_else(|| ctx.cwd.clone(), |path| ctx.cwd.join(path));
            let path = self.definition_dir.as_ref().map_or_else(
                || cwd.join(&self.reference),
                |dir| cwd.join(dir).join(&self.reference),
            );
            let path = if path.is_dir() {
                path.join("workflow.json")
            } else {
                path
            };
            let bytes = if path.exists() {
                std::fs::read(path).map_err(|error| error.to_string())
            } else {
                let reference =
                    resolve::classify(&self.reference, self.definition_dir.as_deref(), &cwd);
                resolve::resolve(reference, &cwd, &ctx.app_root, self.scope)
                    .map_err(|error| error.to_string())
                    .and_then(|selected| {
                        let query = WorkflowQuery {
                            name: selected.name,
                            scope: WorkflowScope::Auto,
                            origin_id: Some(selected.origin),
                            include_deactivated: false,
                        };
                        selected
                            .catalog
                            .load_resolved(&query)
                            .map_err(|error| error.to_string())
                            .and_then(|(_, bundle)| {
                                serde_json::to_vec(&bundle.workflow)
                                    .map_err(|error| error.to_string())
                            })
                    })
            };
            let bytes = match bytes {
                Ok(bytes) => bytes,
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            };
            let mut payloads = noko_workflow::validate::NodePayloads::new();
            if self.host.is_some()
                || self.strict_host
                || self
                    .node_patch
                    .as_ref()
                    .is_some_and(|patches| !patches.is_empty())
            {
                let result = (|| -> Result<_, String> {
                    let reference =
                        resolve::classify(&self.reference, self.definition_dir.as_deref(), &cwd);
                    let selected = resolve::resolve(reference, &cwd, &ctx.app_root, self.scope)
                        .map_err(|error| error.to_string())?;
                    let query = WorkflowQuery {
                        name: selected.name,
                        scope: WorkflowScope::Auto,
                        origin_id: Some(selected.origin),
                        include_deactivated: false,
                    };
                    let (_, bundle) = selected
                        .catalog
                        .load_resolved(&query)
                        .map_err(|error| error.to_string())?;
                    Ok(bundle.node_payloads)
                })();
                payloads = match result {
                    Ok(payloads) => payloads,
                    Err(error) => {
                        eprintln!("{error}");
                        return ExitStatus::Failure;
                    }
                };
                if let Some(patches) = &self.node_patch
                    && let Err(error) = super::inspect::patch_payloads(patches, &mut payloads)
                {
                    eprintln!("{error}");
                    return ExitStatus::Failure;
                }
            }
            let validation =
                noko_workflow::validate::validate_authored_bytes(&bytes).and_then(|workflow| {
                    if !self.executable
                        && payloads.is_empty()
                        && self.host.is_none()
                        && !self.strict_host
                    {
                        return Ok(());
                    }
                    let definition = noko_workflow::model::WorkflowDefinition::materialize(
                        workflow,
                    )
                    .map_err(|error| {
                        vec![noko_workflow::validate::ValidationIssue {
                            path: "/steps".into(),
                            code: "invalidId".into(),
                            message: error.to_string(),
                        }]
                    })?;
                    if let Err(message) = check_host(
                        &definition,
                        &payloads,
                        self.host.as_deref(),
                        self.strict_host,
                        &ctx.env,
                    ) {
                        return Err(vec![noko_workflow::validate::ValidationIssue {
                            path: "/requiredEnvironment".into(),
                            code: "hostCompatibility".into(),
                            message,
                        }]);
                    }
                    if !self.executable && self.node_patch.is_none() {
                        return Ok(());
                    }
                    let allowed = noko_server::builtin_execution::LOCAL_DATA_BUILTINS
                        .iter()
                        .filter_map(|id| noko_workflow::model::PluginId::new(*id).ok())
                        .collect();
                    let catalog = noko_workflow::validate::PluginCatalog { allowed };
                    let context = noko_workflow::validate::ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    };
                    noko_workflow::validate::DefaultValidator
                        .validate_with_payloads(definition, &payloads, &context)
                        .map(|_| ())
                });
            match validation {
                Ok(_) => {
                    if self.output == "json" || self.output == "jsonl" {
                        println!("{{\"valid\":true,\"diagnostics\":[]}}");
                    } else {
                        println!("workflow is valid");
                    }
                    ExitStatus::Success
                }
                Err(issues) => {
                    if self.output == "json" {
                        println!(
                            "{}",
                            serde_json::json!({"valid":false,"diagnostics":issues})
                        );
                    } else if self.output == "jsonl" {
                        for issue in issues {
                            println!("{}", serde_json::json!(issue));
                        }
                    } else {
                        for issue in issues {
                            eprintln!("{}: {} ({})", issue.path, issue.message, issue.code);
                        }
                    }
                    ExitStatus::Failure
                }
            }
        })
    }
}

/// Check the local environment without exposing values; remote inventories are not configured.
pub(super) fn check_host(
    definition: &noko_workflow::model::WorkflowDefinition,
    payloads: &noko_workflow::validate::NodePayloads,
    host: Option<&str>,
    strict: bool,
    env: &noko_sandbox::EnvMap,
) -> Result<(), String> {
    if host.is_none() && !strict {
        return Ok(());
    }
    if host.is_some_and(|host| !matches!(host, "local" | "localhost")) {
        let message = format!(
            "host inventory unavailable for {}",
            host.unwrap_or_default()
        );
        if strict {
            return Err(message);
        }
        eprintln!("warning: {message}");
        return Ok(());
    }
    let names = noko_workflow::requirements::environment_names(definition, payloads, None)
        .map_err(|error| error.to_string())?;
    let missing: Vec<_> = names
        .iter()
        .filter(|name| !env.contains_key(*name))
        .collect();
    if !missing.is_empty() {
        let message = format!(
            "missing required environment variables: {}",
            missing
                .into_iter()
                .map(String::as_str)
                .collect::<Vec<_>>()
                .join(", ")
        );
        if strict {
            return Err(message);
        }
        eprintln!("warning: {message}");
    }
    Ok(())
}
