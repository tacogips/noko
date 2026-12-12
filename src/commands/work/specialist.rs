//! Specialist CLI operations over the specialist supervisor store.
//! Relative `--state-root` and `--specialist-config` paths use `--working-dir`.
//! Catalog state roots open a store; catalog data resides in the working directory.
mod execution;
mod reconcile;
mod serve;
mod tracker;
mod transport;
use super::super::{Invocation, Parsed, UsageError};
use crate::{cli::exit::ExitStatus, composition::Composition};
use noko_cliargs::{Scanner, Token};
use noko_specialist::{
    status_reply,
    store::{SpecialistError, SqliteSpecialistStore, TaskState},
};
use std::{collections::BTreeMap, future::Future, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

fn sorted_payload(mut value: serde_json::Value) -> String {
    value.sort_all_objects();
    value.to_string()
}

struct LeafHelp {
    action: String,
    options: Vec<&'static str>,
}

impl Invocation for LeafHelp {
    fn execute<'a>(
        self: Box<Self>,
        _: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            println!(
                "Usage: noko specialist {} [options]\n{}",
                self.action,
                self.options.join(" ")
            );
            ExitStatus::Success
        })
    }
}

struct Command {
    action: String,
    id: Option<String>,
    options: BTreeMap<String, String>,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let mut scanner = Scanner::new(argv);
    let action = match scanner.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError(help().into())),
    };
    let path = format!("noko specialist {action}");
    let allowed = crate::cli::inventory::cli_inventory()
        .into_iter()
        .find(|(p, _)| *p == path)
        .map(|(_, options)| options)
        .ok_or_else(|| UsageError(help().into()))?;
    if argv.len() == 2 && matches!(argv[1].as_str(), "--help" | "-h") {
        return Ok(Box::new(LeafHelp {
            action: action.clone(),
            options: match action.as_str() {
                "serve" => vec![
                    "--transport-config",
                    "--workflow",
                    "--specialist-config",
                    "--variables",
                    "--once",
                    "--cursor",
                    "--limit",
                    "--mock-scenario",
                    "--state-root",
                    "--working-dir",
                ],
                "reconcile" => vec![
                    "--event-id",
                    "--expected-generation",
                    "--remote-receipt-id",
                    "--task-id",
                    "--request-id",
                    "--expected-version",
                    "--outcome",
                    "--evidence",
                    "--state-root",
                    "--working-dir",
                ],
                _ => allowed.to_vec(),
            },
        }));
    }
    let mut id = None;
    let mut options = BTreeMap::new();
    while let Some(token) = scanner.next_token() {
        let (name, value) = match token {
            Token::Positional(value) if id.is_none() => {
                id = Some(value);
                continue;
            }
            Token::LongFlag(name) if name == "once" => (name, "true".into()),
            Token::LongFlag(name) => {
                let value = scanner
                    .consume_value(true)
                    .map_err(|e| UsageError(e.to_string()))?;
                (name, value)
            }
            Token::AttachedValue { flag, value } if flag != "once" && !value.is_empty() => {
                (flag, value)
            }
            _ => return Err(UsageError("invalid specialist arguments".into())),
        };
        if action == "serve"
            && [
                "event-id",
                "expected-generation",
                "remote-receipt-id",
                "task-id",
                "request-id",
                "expected-version",
                "outcome",
                "evidence",
            ]
            .contains(&name.as_str())
        {
            return Err(UsageError(format!(
                "--{name} is only supported by specialist reconcile"
            )));
        }
        if !allowed.contains(&format!("--{name}").as_str())
            && !(action == "serve"
                && [
                    "state-root",
                    "working-dir",
                    "workflow",
                    "specialist-config",
                    "variables",
                ]
                .contains(&name.as_str()))
            && !(action == "reconcile"
                && [
                    "working-dir",
                    "event-id",
                    "expected-generation",
                    "remote-receipt-id",
                    "task-id",
                    "request-id",
                    "expected-version",
                    "outcome",
                    "evidence",
                ]
                .contains(&name.as_str()))
        {
            return Err(UsageError(format!("unknown option --{name}")));
        }
        if options.insert(name, value).is_some() {
            return Err(UsageError("duplicate specialist option".into()));
        }
    }
    if action == "reconcile" {
        reconcile::validate(&options).map_err(UsageError)?;
    }
    if action == "serve"
        && let Some(limit) = options.get("limit")
        && !limit.parse::<usize>().is_ok_and(|n| (1..=200).contains(&n))
    {
        return Err(UsageError("--limit must be between 1 and 200".into()));
    }
    let needs_id = matches!(action.as_str(), "submit" | "status" | "cancel" | "execute");
    if needs_id != id.is_some() {
        return Err(UsageError(
            "incorrect specialist identifier arguments".into(),
        ));
    }
    Ok(Box::new(Command {
        action,
        id,
        options,
    }))
}

impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.run(ctx, cancel).await {
                Ok(mut value) => {
                    value.sort_all_objects();
                    println!("{value}");
                    ExitStatus::Success
                }
                Err(error) => {
                    eprintln!("specialist: {error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

impl Command {
    async fn run(
        &self,
        ctx: &Composition,
        cancel: CancellationToken,
    ) -> Result<serde_json::Value, String> {
        let cwd = self
            .options
            .get("working-dir")
            .map_or_else(|| ctx.cwd.clone(), |v| ctx.cwd.join(v));
        if self.action == "catalog" || self.action == "catalog-refresh" {
            if let Some(root) = self.options.get("state-root") {
                let _ = open_store(&cwd.join(root))?;
            }
            let cards = specialist_cards_from_db(ctx, &cwd)?;
            let reply = serde_json::json!({"cards": cards});
            if self.action == "catalog-refresh" {
                let noko_dir = cwd.join(".noko");
                noko_fsafe::ensure_private_dir(&noko_dir, &Default::default())
                    .map_err(|e| e.to_string())?;
                let payload = serde_json::to_vec_pretty(&reply).map_err(|e| e.to_string())?;
                noko_fsafe::Root::open(&noko_dir, true, None)
                    .map_err(|e| e.to_string())?
                    .write_atomic("specialist-catalog.json", &payload, 0o600)
                    .map_err(|e| e.to_string())?;
            }
            return Ok(reply);
        }
        let root = self
            .options
            .get("state-root")
            .map_or_else(|| ctx.app_root.join("sessions"), |v| cwd.join(v));
        let db = open_store(&root)?;
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().map_err(|e| e.to_string())?;
        match self.action.as_str() {
            "execute" => {
                execution::execute(
                    &store,
                    self.id.as_deref().ok_or("missing dispatch id")?,
                    &cwd,
                    &execution::EnvironmentRunner {
                        ctx,
                        #[cfg(test)]
                        scenario: None,
                    },
                    cancel,
                )
                .await
            }
            "serve" => {
                serve::serve(
                    &store,
                    &self.options,
                    &cwd,
                    &execution::EnvironmentRunner {
                        ctx,
                        #[cfg(test)]
                        scenario: None,
                    },
                    &ctx.env,
                    &ctx.home,
                    cancel,
                )
                .await
            }
            "submit" => {
                let workflow = self
                    .options
                    .get("workflow")
                    .ok_or("--workflow is required")?;
                let session_store = crate::composition::session_store::LocalSessionStore::open(ctx)
                    .map_err(|e| e.to_string())?;
                let cwd_ctx = Composition {
                    cwd: cwd.clone(),
                    ..ctx.clone()
                };
                crate::composition::execution::resolve::resolve_db_workflow(
                    &cwd_ctx,
                    &session_store,
                    workflow,
                    None,
                    false,
                )
                .map_err(|e| format!("workflow selection: {e}"))?;
                let config = self
                    .options
                    .get("specialist-config")
                    .ok_or("--specialist-config is required")?;
                let config =
                    std::fs::read_to_string(cwd.join(config)).map_err(|e| e.to_string())?;
                let variables: serde_json::Value = serde_json::from_str(
                    self.options.get("variables").map_or("{}", String::as_str),
                )
                .map_err(|e| format!("invalid variables JSON: {e}"))?;
                let payload = sorted_payload(
                    serde_json::json!({"workflow": workflow, "specialistConfig": config, "variables": variables}),
                );
                let id = self.id.as_deref().ok_or("missing request id")?;
                let created = store
                    .immediate(|tx| {
                        let created = store.ingest_request_tx(
                            tx,
                            id,
                            "cli",
                            payload.as_bytes(),
                            chrono::Utc::now(),
                        )?;
                        status_reply::enqueue_continuation_tx(tx, id, id, &payload)?;
                        Ok(created)
                    })
                    .map_err(|e| e.to_string())?;
                Ok(serde_json::json!({"taskId": id, "created": created, "state": "queued"}))
            }
            "status" | "cancel" => {
                let id = self.id.as_deref().ok_or("missing task id")?;
                let task = store
                    .immediate(|tx| {
                        // CLI task IDs are globally unique; lookup intentionally spans principals.
                        let task = execution::task_by_id(tx, id)?;
                        if self.action == "cancel" {
                            let state = match task.state.as_str() {
                                "queued" => TaskState::Queued,
                                "running" => TaskState::Running,
                                "needs_clarification" => TaskState::NeedsClarification,
                                _ => return Err(SpecialistError::InvalidTransition),
                            };
                            store.transition_tx(
                                tx,
                                id,
                                task.version,
                                state,
                                TaskState::CancelRequested,
                                chrono::Utc::now(),
                            )?;
                        }
                        execution::task_by_id(tx, id)
                    })
                    .map_err(|e| e.to_string())?;
                Ok(
                    serde_json::json!({"taskId": task.task_id, "state": task.state, "owner": task.owner, "version": task.version}),
                )
            }
            "reconcile" => reconcile::run(&store, &self.options),
            "smoke" => execution::smoke(&store),
            _ => Err("unknown specialist action".into()),
        }
    }
}
fn specialist_cards_from_db(
    ctx: &Composition,
    cwd: &Path,
) -> Result<Vec<noko_registry::compact::SpecialistCard>, String> {
    let store = crate::composition::session_store::LocalSessionStore::open(ctx)
        .map_err(|e| e.to_string())?;
    let visibility = crate::composition::execution::resolve::caller_visibility_for(cwd, None);
    let filter = noko_store_sqlite::workflows::WorkflowListFilter {
        visibility,
        active: Some(true),
        ..Default::default()
    };
    let records = noko_store_sqlite::workflows::list_visible_workflows(&store.store, &filter)
        .map_err(|e| e.to_string())?;
    let mut cards = Vec::with_capacity(records.len());
    for record in records {
        let value: serde_json::Value =
            serde_json::from_str(&record.definition_json).unwrap_or_default();
        let summary = value["shortSummary"]
            .as_str()
            .or_else(|| value["description"].as_str())
            .unwrap_or("")
            .to_owned();
        let tags = value["tags"]
            .as_array()
            .map(|items| {
                items
                    .iter()
                    .filter_map(serde_json::Value::as_str)
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default();
        let domain = value["domain"].as_str().unwrap_or("").to_owned();
        let scope = match record.source_scope {
            Some(noko_store_sqlite::workflows::PackageScope::Project) => "project",
            _ => "user",
        }
        .to_owned();
        let source = match record.source_kind {
            noko_store_sqlite::workflows::WorkflowSourceKind::User => {
                noko_registry::catalog::CatalogSource::Mutable
            }
            noko_store_sqlite::workflows::WorkflowSourceKind::Package => {
                noko_registry::catalog::CatalogSource::Package
            }
        };
        cards.push(noko_registry::compact::SpecialistCard {
            card: noko_registry::compact::Card {
                scope,
                origin_id: format!("db:{}", record.id),
                workflow_id: record.id.clone(),
                short_summary: summary,
                tags,
                domain,
            },
            workflow_name: record.id,
            source,
            revision: format!("sha256:{}", record.digest),
            active: record.active,
        });
    }
    cards.sort_by(|a, b| {
        (
            a.card.scope.as_str(),
            a.card.origin_id.as_str(),
            a.card.workflow_id.as_str(),
        )
            .cmp(&(
                b.card.scope.as_str(),
                b.card.origin_id.as_str(),
                b.card.workflow_id.as_str(),
            ))
    });
    Ok(cards)
}
fn open_store(root: &Path) -> Result<noko_store_sqlite::SqliteStore, String> {
    noko_fsafe::ensure_private_dir(root, &Default::default()).map_err(|e| e.to_string())?;
    noko_store_sqlite::schema::open(root)
        .map(noko_store_sqlite::SqliteStore::from_database)
        .map_err(|e| e.to_string())
}
pub(super) fn help() -> &'static str {
    "Usage: noko specialist <catalog|catalog-refresh|submit|status|cancel|execute|reconcile|smoke|serve> [options]\nServe: --transport-config --workflow --specialist-config --variables --once --cursor --limit --mock-scenario --state-root --working-dir\nReconcile: --event-id --expected-generation --remote-receipt-id --task-id --request-id --expected-version --outcome --evidence --state-root --working-dir
--limit applies to mock scenarios only."
}

#[cfg(test)]
mod sorted_payload_tests {
    #[test]
    fn sorted_payload_has_stable_nested_bytes() {
        let value = serde_json::from_str(r#"{"z":{"b":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(super::sorted_payload(value), r#"{"a":0,"z":{"a":2,"b":1}}"#);
    }
}
