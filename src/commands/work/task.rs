//! Work Runtime commands. Read paths never initialize the session store.
use super::super::{Invocation, Parsed, UsageError};
use crate::{cli::exit::ExitStatus, composition::Composition};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
};
use tokio_util::sync::CancellationToken;

mod claimed;
mod local;
mod remote;
mod run;

struct TaskCommand {
    action: String,
    id: Option<String>,
    values: BTreeMap<String, String>,
    flags: BTreeSet<String>,
    sinks: Vec<String>,
}

pub(super) fn parse(argv: &[String]) -> Parsed {
    let Some(action) = argv.first() else {
        return Err(UsageError("expected task command".into()));
    };
    let actions = [
        "list",
        "show",
        "run",
        "decide",
        "handover",
        "takeover",
        "answer",
        "handovers",
        "reconcile",
        "serve",
    ];
    if !actions.contains(&action.as_str()) {
        return Err(UsageError("unknown task command".into()));
    }
    let path = format!("noko task {action}");
    let options = crate::cli::inventory::cli_inventory()
        .into_iter()
        .find(|(p, _)| *p == path)
        .map(|(_, o)| o)
        .unwrap_or_default();
    let mut cmd = TaskCommand {
        action: action.clone(),
        id: None,
        values: BTreeMap::new(),
        flags: BTreeSet::new(),
        sinks: Vec::new(),
    };
    let mut iter = argv[1..].iter();
    while let Some(arg) = iter.next() {
        if let Some(name) = arg.strip_prefix("--") {
            if !options.contains(&format!("--{name}").as_str())
                && !(action == "handovers" && name == "output")
            {
                return Err(UsageError(format!("unknown option --{name}")));
            }
            if ["scope", "working-dir"].contains(&name)
                || (name == "output" && !["list", "handovers"].contains(&action.as_str()))
            {
                return Err(UsageError(format!(
                    "--{name} is not supported by task commands"
                )));
            }
            if name == "manager-session-id" {
                return Err(UsageError("--manager-session-id is not supported".into()));
            }
            if name == "auth-token" {
                return Err(UsageError(
                    "--auth-token is not accepted; use --auth-token-env".into(),
                ));
            }
            if [
                "dry-run",
                "accept",
                "reject",
                "rerun",
                "cancel",
                "now",
                "force-orphan",
                "use-default",
                "expired-leases",
                "takeover",
                "once",
            ]
            .contains(&name)
            {
                cmd.flags.insert(name.to_owned());
                continue;
            }
            let value = iter
                .next()
                .ok_or_else(|| UsageError(format!("--{name} requires a value")))?;
            if name == "output" && !matches!(value.as_str(), "text" | "json") {
                return Err(UsageError("invalid task output format".into()));
            }
            if value.starts_with("--") {
                return Err(UsageError(format!("--{name} requires a value")));
            }
            if name == "limit" && !value.parse::<usize>().is_ok_and(|n| n > 0) {
                return Err(UsageError("--limit requires a positive integer".into()));
            }
            match name {
                "sink" if action == "handover" => cmd.sinks.push(value.clone()),
                "sink" => {
                    return Err(UsageError(
                        "--sink is not supported for this task command".into(),
                    ));
                }
                "auth-token" => unreachable!(),
                _ => {
                    cmd.values.insert(name.to_owned(), value.clone());
                }
            }
        } else if cmd.id.replace(arg.clone()).is_some() {
            return Err(UsageError("unexpected task argument".into()));
        }
    }
    let requires_id =
        ["show", "run", "decide", "handover", "takeover", "answer"].contains(&action.as_str());
    if requires_id != cmd.id.is_some() {
        return Err(UsageError("incorrect task identifier arguments".into()));
    }
    Ok(Box::new(cmd))
}

impl Invocation for TaskCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if matches!(self.action.as_str(), "takeover" | "serve")
                && let Some(name) = self.values.get("auth-token-env")
                && ctx.env.get(name).is_none_or(|v| v.is_empty())
            {
                eprintln!("handover authentication environment variable is missing or empty");
                return ExitStatus::Failure;
            }
            let runtime_cfg = match ctx.runtime_config() {
                Ok(cfg) => cfg,
                Err(e) => {
                    eprintln!("{e}");
                    return ExitStatus::Usage;
                }
            };
            let Some(root) = runtime_cfg
                .paths
                .database
                .parent()
                .map(std::path::Path::to_path_buf)
            else {
                eprintln!("configured database path has no parent directory");
                return ExitStatus::Usage;
            };
            match self.action.as_str() {
                "handovers" => match noko_work::workstore::handover::awaiting_handovers(&root) {
                    Ok(rows) => {
                        if self.values.get("output").is_some_and(|v| v == "json") {
                            let handovers: Vec<_> = rows
                                .iter()
                                .map(|row| {
                                    serde_json::json!({
                                        "id": row.id,
                                        "taskId": row.handover.task_id,
                                        "status": row.handover.status,
                                    })
                                })
                                .collect();
                            println!("{}", serde_json::json!({"handovers": handovers}));
                        } else {
                            for row in rows {
                                println!(
                                    "{} {} {}",
                                    row.id, row.handover.task_id, row.handover.status
                                );
                            }
                        }
                        ExitStatus::Success
                    }
                    Err(e) => {
                        eprintln!("{e}");
                        ExitStatus::Failure
                    }
                },
                "list" | "show" => read_tasks(
                    &root,
                    self.id.as_deref(),
                    self.values.get("output").is_some_and(|v| v == "json"),
                    self.values.get("limit").and_then(|v| v.parse().ok()),
                ),
                "run" if self.flags.contains("dry-run") => {
                    preview(&root, self.id.as_deref().unwrap_or_default())
                }
                "run" => {
                    run::execute(ctx, &root, self.id.as_deref().unwrap_or_default(), cancel).await
                }
                "decide" => local::decide(
                    ctx,
                    &root,
                    self.id.as_deref().unwrap_or_default(),
                    &self.values,
                    &self.flags,
                ),
                "takeover" | "serve" => {
                    remote::execute(
                        &self.action,
                        ctx,
                        &root,
                        self.id.as_deref(),
                        &self.values,
                        &self.flags,
                        cancel,
                    )
                    .await
                }
                "reconcile" => local::reconcile(ctx, &root, &self.flags),
                "handover" => local::handover(
                    ctx,
                    &root,
                    self.id.as_deref().unwrap_or_default(),
                    &self.values,
                    &self.flags,
                    &self.sinks,
                ),
                "answer" => local::answer(
                    ctx,
                    &root,
                    self.id.as_deref().unwrap_or_default(),
                    &self.values,
                    &self.flags,
                ),
                _ => {
                    eprintln!("task {} is not yet implemented", self.action);
                    ExitStatus::Failure
                }
            }
        })
    }
}
fn read_tasks(
    root: &std::path::Path,
    id: Option<&str>,
    json: bool,
    limit: Option<usize>,
) -> ExitStatus {
    let result = (|| -> Result<Vec<String>, String> {
        let Some(db) = noko_work::workstore::open_read_only(root).map_err(|e| e.to_string())?
        else {
            return Ok(Vec::new());
        };
        let conn = db.connection();
        let exists: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_tasks')", [], |r| r.get(0)).map_err(|e| e.to_string())?;
        if !exists {
            return Ok(Vec::new());
        }
        let mut stmt = conn
            .prepare("SELECT payload_json FROM work_tasks WHERE (?1 IS NULL OR id=?1) ORDER BY id")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([id], |r| r.get::<_, String>(0))
            .map_err(|e| e.to_string())?;
        rows.take(limit.unwrap_or(usize::MAX))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())
    })();
    match result {
        Ok(rows) if id.is_some() && rows.is_empty() => {
            eprintln!("task not found");
            ExitStatus::Failure
        }
        Ok(rows) => {
            if json {
                let tasks = rows
                    .iter()
                    .map(|row| serde_json::from_str::<serde_json::Value>(row))
                    .collect::<Result<Vec<_>, _>>();
                return match tasks {
                    Ok(tasks) => {
                        println!("{}", serde_json::json!({"tasks": tasks}));
                        ExitStatus::Success
                    }
                    Err(error) => {
                        eprintln!("{error}");
                        ExitStatus::Failure
                    }
                };
            }
            for row in rows {
                println!("{row}");
            }
            ExitStatus::Success
        }
        Err(e) => {
            eprintln!("{e}");
            ExitStatus::Failure
        }
    }
}
pub(super) fn help() -> &'static str {
    "Usage: noko task <list|show|run|decide|handover|takeover|answer|handovers|reconcile|serve> [options]\nList options: --output text|json --limit N"
}

fn preview(root: &std::path::Path, id: &str) -> ExitStatus {
    let result = noko_work::ids::TaskId::new(id)
        .map_err(|e| e.to_string())
        .and_then(|id| {
            noko_work::dispatch::LocalExecutionPreview::initialize(root, &id)
                .map(noko_work::dispatch::LocalExecutionPreview::into_task)
                .map_err(|e| e.to_string())
        });
    match result {
        Ok(Some(task)) => match serde_json::to_string(&task) {
            Ok(value) => {
                println!("{value}");
                ExitStatus::Success
            }
            Err(error) => {
                eprintln!("{error}");
                ExitStatus::Failure
            }
        },
        Ok(None) => {
            eprintln!("task not found");
            ExitStatus::Failure
        }
        Err(error) => {
            eprintln!("{error}");
            ExitStatus::Failure
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn task_list_rejects_removed_session_store_flag() {
        let argv: Vec<String> = ["list", "--session-store", "/tmp/s"]
            .into_iter()
            .map(String::from)
            .collect();
        assert!(matches!(parse(&argv), Err(UsageError(_))));
    }
}
