//! Read verified workflow bundle snapshots.
use crate::{
    cli::exit::ExitStatus,
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
    service::RegistryService,
    wfhistory::{
        identity::{BundleIdentity, HistoryScope, HistorySourceKind},
        root::open_history_root,
        snapshots::{SnapshotError, is_safe_snapshot_cursor},
    },
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
struct Versions {
    action: String,
    args: Vec<String>,
    output: String,
    yes: bool,
    limit: usize,
    before: Option<String>,
}
pub(super) fn parse(action: &str, argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let mut args = Vec::new();
    let mut output = "text".to_string();
    let mut yes = false;
    let mut limit = 100;
    let mut before = None;
    while let Some(token) = scanner.next_token() {
        match token {
            Token::Positional(v) => args.push(v),
            Token::LongFlag(flag) if flag == "yes" && action == "restore" => yes = true,
            Token::LongFlag(flag) if flag == "before-snapshot" && action == "versions" => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                before = Some(value);
            }
            Token::LongFlag(flag) if flag == "limit" && action == "versions" => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                limit = value
                    .parse::<usize>()
                    .map_err(|_| UsageError("invalid limit".into()))?;
                if !(1..=1000).contains(&limit) {
                    return Err(UsageError("invalid limit".into()));
                }
            }
            Token::LongFlag(flag) if flag == "output" => {
                output = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                if !matches!(output.as_str(), "json" | "text") {
                    return Err(UsageError("invalid output format".into()));
                }
            }
            _ => return Err(UsageError("invalid version arguments".into())),
        }
    }
    let required = match action {
        "versions" => 1,
        "show" | "restore" => 2,
        "diff" => 3,
        _ => return Err(UsageError("invalid version command".into())),
    };
    if args.len() != required {
        return Err(UsageError(format!(
            "expected {required} positional argument(s)"
        )));
    }
    Ok(Box::new(Versions {
        action: action.into(),
        args,
        output,
        yes,
        limit,
        before,
    }))
}
impl Invocation for Versions {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self
                .before
                .as_deref()
                .is_some_and(|id| !is_safe_snapshot_cursor(id))
            {
                eprintln!("invalid snapshot cursor");
                return ExitStatus::Failure;
            }
            let mut error_status = ExitStatus::Failure;
            let result = (|| -> Result<serde_json::Value, String> {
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
                let query = WorkflowQuery {
                    name: self.args[0].clone(),
                    scope: WorkflowScope::Auto,
                    origin_id: None,
                    include_deactivated: true,
                };
                let (entry, bundle) = catalog.load_resolved(&query).map_err(|e| e.to_string())?;
                if !entry.mutable {
                    return Err("workflow history requires an owned mutable workflow".into());
                }
                let path = bundle
                    .configured_workflow_directory
                    .canonicalize()
                    .map_err(|e| e.to_string())?;
                let ownership = path.to_str().ok_or("invalid workflow path")?.to_owned();
                let target = BundleIdentity {
                    workflow_id: entry.workflow_id,
                    source_scope: HistoryScope::User,
                    source_kind: HistorySourceKind::AuthoredWorkflow,
                    workflow_directory: ownership.clone(),
                    ownership_root: ownership,
                    package_directory: None,
                    package_name: None,
                    package_version: None,
                    workflow_contract_version: None,
                    source_mutable: true,
                };
                let store = open_history_root(&target, &ctx.cwd, &ctx.app_root, None, None)
                    .map_err(|e| e.to_string())?;
                match self.action.as_str() {
                    "versions" => serde_json::to_value(
                        store
                            .list_bundles(&target, self.limit, self.before.as_deref())
                            .map_err(|e| {
                                if matches!(e, SnapshotError::NotFound) {
                                    error_status = ExitStatus::Usage;
                                }
                                e.to_string()
                            })?,
                    )
                    .map_err(|e| e.to_string()),
                    "show" => serde_json::to_value(
                        store
                            .read_bundle(&self.args[1], &target)
                            .map_err(|e| e.to_string())?
                            .0,
                    )
                    .map_err(|e| e.to_string()),
                    "restore" => {
                        if !self.yes {
                            return Err("restore requires --yes".into());
                        }
                        let temp = ctx.app_root.join("tmp");
                        noko_fsafe::ensure_private_dir(&temp, &Default::default())
                            .map_err(|e| e.to_string())?;
                        let mut builder = tempfile::Builder::new();
                        builder.prefix("workflow-restore-");
                        #[cfg(unix)]
                        {
                            use std::os::unix::fs::PermissionsExt;
                            builder.permissions(std::fs::Permissions::from_mode(0o700));
                        }
                        let scratch = builder.tempdir_in(&temp).map_err(|e| e.to_string())?;
                        let staged = scratch.path().join("bundle");
                        store
                            .restore_bundle(&self.args[1], &target, &staged)
                            .map_err(|e| e.to_string())?;
                        let current = registry
                            .open(&target.workflow_id, &|_| true)
                            .map_err(|e| e.to_string())?;
                        let service = RegistryService::with_catalog(registry, catalog);
                        let query = WorkflowQuery {
                            name: target.workflow_id.clone(),
                            scope: WorkflowScope::User,
                            origin_id: Some(entry.candidate.origin_id.clone()),
                            include_deactivated: false,
                        };
                        let result = service
                            .update(&query, &current.definition_revision, &staged, &|_| true)
                            .map_err(|e| e.to_string());
                        let result = result?;
                        Ok(serde_json::json!(result))
                    }
                    "diff" => {
                        let a = store
                            .read_bundle(&self.args[1], &target)
                            .map_err(|e| e.to_string())?
                            .0;
                        let b = store
                            .read_bundle(&self.args[2], &target)
                            .map_err(|e| e.to_string())?
                            .0;
                        Ok(
                            serde_json::json!({"from":a,"to":b,"equal":a.bundle_digest == b.bundle_digest}),
                        )
                    }
                    _ => unreachable!(),
                }
            })();
            match result {
                Ok(mut v) => {
                    v.sort_all_objects();
                    if self.output == "json" {
                        if self.action == "versions" {
                            println!("{}", serde_json::json!({"snapshots": v}));
                        } else {
                            println!("{v}");
                        }
                    } else {
                        println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
                    }
                    ExitStatus::Success
                }
                Err(e) => {
                    eprintln!("{e}");
                    error_status
                }
            }
        })
    }
}
