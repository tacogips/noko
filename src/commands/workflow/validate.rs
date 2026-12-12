//! Validate DB workflows or external files/bundles without mutating SQLite (`noko workflow validate`, D39 §5.1).
#![forbid(unsafe_code)]

use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin};

use noko_cliargs::{Scanner, Token};
use noko_registry::bundle::{noderef::NodeRefError, resolved::BundleError};
use noko_store_sqlite::workflows::PackageScope;
use noko_workflow::{
    model::{NodeId, WorkflowDefinition},
    validate::{
        DefaultValidator, NodePayloads, ValidationContext, ValidationIssue, validate_authored_bytes,
    },
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        execution::{
            build::db_stage::{materialize_bundle_for_db, reconstruct_and_stage_db_workflow},
            resolve::caller_visibility_for,
        },
        session_store::LocalSessionStore,
    },
};

use super::db_helpers::{
    check_removed_flag, load_visible_db_snapshot, parse_package_scope, resolve_db_parent,
    resolve_input_path, trusted_plugin_catalog_for,
};

struct Validate {
    id: Option<String>,
    file: Option<PathBuf>,
    working_dir: Option<PathBuf>,
    output: String,
    scope: Option<PackageScope>,
    _executable: bool,
    node_patch: Option<BTreeMap<String, noko_workflow::instance::NodePatch>>,
    host: Option<String>,
    strict_host: bool,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scan = Scanner::new(argv);
    let mut id = None;
    let mut file = None;
    let mut working_dir = None;
    let mut output = None;
    let mut scope = None;
    let mut executable = false;
    let mut node_patch = None;
    let mut host = None;
    let mut strict_host = false;

    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) if id.is_none() => id = Some(value),
            Token::LongFlag(flag) => {
                check_removed_flag(&flag)?;
                match flag.as_str() {
                    "executable" => {
                        executable = true;
                        continue;
                    }
                    "strict-host" => {
                        strict_host = true;
                        continue;
                    }
                    "structure" => continue,
                    _ => {}
                }
                let value = scan
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                match flag.as_str() {
                    "file" if file.is_none() => file = Some(PathBuf::from(value)),
                    "scope" => scope = parse_package_scope(&value)?,
                    "working-dir" if working_dir.is_none() => working_dir = Some(value.into()),
                    "host" => host = Some(value),
                    "node-patch" => node_patch = Some(super::inspect::parse_patches(&value)?),
                    "output"
                        if output.is_none()
                            && matches!(value.as_str(), "text" | "json" | "jsonl") =>
                    {
                        output = Some(value);
                    }
                    _ => return Err(UsageError(format!("unsupported option --{flag}"))),
                }
            }
            _ => return Err(UsageError("invalid workflow validation arguments".into())),
        }
    }

    if id.is_some() && file.is_some() {
        return Err(UsageError(
            "cannot specify both a workflow id and --file".into(),
        ));
    }
    if id.is_none() && file.is_none() {
        return Err(UsageError("missing workflow id or --file <path>".into()));
    }

    Ok(Box::new(Validate {
        id,
        file,
        working_dir,
        output: output.unwrap_or_else(|| "text".into()),
        scope,
        _executable: executable,
        node_patch,
        host,
        strict_host,
    }))
}

fn decode_payloads(payloads_json: &str) -> Result<NodePayloads, String> {
    let val: Value = serde_json::from_str(payloads_json).map_err(|e| e.to_string())?;
    let Some(obj) = val.as_object() else {
        return Err("payloads_json must be a JSON object".into());
    };
    let mut payloads = NodePayloads::new();
    for (k, v) in obj {
        let node_id = NodeId::new(k).map_err(|e| e.to_string())?;
        payloads.insert(node_id, v.clone());
    }
    Ok(payloads)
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
            let mut catalog = trusted_plugin_catalog_for(ctx);
            if !self._executable
                && let Some(file_arg) = &self.file
            {
                let path = resolve_input_path(&cwd, file_arg);
                let wf_file = if path.is_dir() {
                    path.join("workflow.json")
                } else {
                    path
                };
                if let Ok(bytes) = std::fs::read(&wf_file)
                    && let Ok(val) = serde_json::from_slice::<Value>(&bytes)
                {
                    for key in ["nodes", "nodeRegistry"] {
                        if let Some(items) = val.get(key).and_then(Value::as_array) {
                            for item in items {
                                if let Some(pid) = item.get("pluginId").and_then(Value::as_str)
                                    && let Ok(parsed) = noko_workflow::model::PluginId::new(pid)
                                {
                                    catalog.allowed.insert(parsed);
                                }
                            }
                        }
                    }
                }
            }
            let validation_ctx = ValidationContext {
                catalog: &catalog,
                actions: &[],
            };

            let loaded: Result<(WorkflowDefinition, NodePayloads), Vec<ValidationIssue>> =
                if let Some(file_arg) = &self.file {
                    let path = resolve_input_path(&cwd, file_arg);
                    let db_exists = ctx
                        .runtime_config()
                        .ok()
                        .is_some_and(|cfg| cfg.paths.database.is_file());
                    let visibility = caller_visibility_for(&cwd, self.scope);
                    let admitted = materialize_bundle_for_db(
                        &path,
                        |parent_id| {
                            if !db_exists {
                                return Err(BundleError::Shared(NodeRefError::Source(format!(
                                    "unknown parent workflow '{parent_id}'"
                                ))));
                            }
                            let store = LocalSessionStore::open(ctx).map_err(|e| {
                                BundleError::Shared(NodeRefError::Source(e.to_string()))
                            })?;
                            resolve_db_parent(ctx, &store, &visibility, parent_id)
                        },
                        &validation_ctx,
                    );
                    match admitted {
                        Ok(admitted) => {
                            let def_res =
                                validate_authored_bytes(admitted.definition_json.as_bytes())
                                    .and_then(|authored| {
                                        WorkflowDefinition::materialize(authored).map_err(|err| {
                                            vec![ValidationIssue {
                                                path: "/steps".into(),
                                                code: "invalidId".into(),
                                                message: err.to_string(),
                                            }]
                                        })
                                    });
                            match (def_res, decode_payloads(&admitted.payloads_json)) {
                                (Ok(def), Ok(payloads)) => Ok((def, payloads)),
                                (Err(issues), _) => Err(issues),
                                (_, Err(msg)) => Err(vec![ValidationIssue {
                                    path: "/payloads".into(),
                                    code: "invalidPayload".into(),
                                    message: msg,
                                }]),
                            }
                        }
                        Err(crate::composition::execution::build::db_stage::DbStageError::Catalog(
                            noko_store_sqlite::workflows::WorkflowCatalogError::ValidationFailed(
                                issues,
                            ),
                        )) => Err(issues),
                        Err(err) => Err(vec![ValidationIssue {
                            path: String::new(),
                            code: "validation".into(),
                            message: err.to_string(),
                        }]),
                    }
                } else {
                    let id = self.id.as_deref().unwrap_or_default();
                    let store = match LocalSessionStore::open(ctx) {
                        Ok(store) => store,
                        Err(err) => {
                            eprintln!("{err}");
                            return ExitStatus::Failure;
                        }
                    };
                    let snapshot = match load_visible_db_snapshot(ctx, &store, id, self.scope, true)
                    {
                        Ok(s) => s,
                        Err(err) => {
                            eprintln!("{err}");
                            return ExitStatus::Failure;
                        }
                    };
                    let staging_parent = ctx.app_root.join("tmp/validate-staging");
                    match reconstruct_and_stage_db_workflow(
                        &snapshot,
                        &staging_parent,
                        &validation_ctx,
                    ) {
                        Ok(staged) => Ok((staged.definition, staged.payloads)),
                        Err(crate::composition::execution::build::db_stage::DbStageError::Catalog(
                            noko_store_sqlite::workflows::WorkflowCatalogError::ValidationFailed(
                                issues,
                            ),
                        )) => Err(issues),
                        Err(err) => Err(vec![ValidationIssue {
                            path: String::new(),
                            code: "validation".into(),
                            message: err.to_string(),
                        }]),
                    }
                };

            let validation = loaded.and_then(|(definition, mut payloads)| {
                if let Some(patches) = &self.node_patch
                    && let Err(message) = super::inspect::patch_payloads(patches, &mut payloads)
                {
                    return Err(vec![ValidationIssue {
                        path: "/nodePatch".into(),
                        code: "invalidPatch".into(),
                        message,
                    }]);
                }
                check_output_schemas(definition.authored(), &payloads)?;
                if let Err(message) = check_host(
                    &definition,
                    &payloads,
                    self.host.as_deref(),
                    self.strict_host,
                    &ctx.env,
                ) {
                    return Err(vec![ValidationIssue {
                        path: "/requiredEnvironment".into(),
                        code: "hostCompatibility".into(),
                        message,
                    }]);
                }
                DefaultValidator
                    .validate_with_payloads(definition, &payloads, &validation_ctx)
                    .map(|_| ())
            });

            match validation {
                Ok(()) => {
                    if self.output == "json" || self.output == "jsonl" {
                        println!("{{\"valid\":true,\"diagnostics\":[]}}");
                    } else {
                        println!("workflow is valid");
                    }
                    ExitStatus::Success
                }
                Err(issues) => {
                    if self.output == "json" {
                        let mut output = json!({"valid": false, "diagnostics": issues});
                        output.sort_all_objects();
                        println!("{output}");
                    } else if self.output == "jsonl" {
                        for issue in issues {
                            let mut output = json!(issue);
                            output.sort_all_objects();
                            println!("{output}");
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

fn check_output_schemas(
    workflow: &noko_workflow::model::AuthoredWorkflow,
    payloads: &NodePayloads,
) -> Result<(), Vec<ValidationIssue>> {
    let Ok(definition) = WorkflowDefinition::materialize(workflow.clone()) else {
        return Ok(());
    };
    let mut issues = noko_workflow::validate::conditional_schema_issues(&definition, payloads);
    issues.extend(noko_workflow::validate::template_dependency_issues(
        &definition,
        payloads,
    ));
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

/// Check the local environment without exposing values; remote inventories are not configured.
pub(super) fn check_host(
    definition: &WorkflowDefinition,
    payloads: &NodePayloads,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_rejects_removed_flags() {
        for flag in [
            "--workflow-definition-dir",
            "--session-store",
            "--mutable",
            "--exclude-mutable",
        ] {
            let argv = vec!["demo".into(), flag.into(), "x".into()];
            assert!(parse(&argv).is_err(), "{flag} must be rejected");
        }
    }
}
