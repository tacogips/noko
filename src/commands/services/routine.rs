//! In-process routine management commands.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use serde_json::{Map, Value, json};
use std::{collections::BTreeMap, future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;
mod schema;

struct Command {
    action: String,
    id: Option<String>,
    options: BTreeMap<String, String>,
    help: bool,
}

pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko routine <create|list|inspect|enable|disable|complete|set-overlap-policy|delete> [options]\n\nOptions: --routine-store --name --task --schedule --every --workflow --completion-criteria --timezone --deactivate-workflow-on-completion --instruction --working-dir --status --limit --output json --note --overlap-policy --max-queued-runs --max-concurrent-runs --clear-overlap-policy"
}

pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let action = argv.first().cloned().unwrap_or_default();
    let mut command = Command {
        action: action.clone(),
        id: None,
        options: BTreeMap::new(),
        help: action.is_empty() || action == "--help" || action == "-h",
    };
    if command.help {
        return Ok(Box::new(command));
    }
    if !matches!(
        action.as_str(),
        "create"
            | "list"
            | "inspect"
            | "enable"
            | "disable"
            | "complete"
            | "set-overlap-policy"
            | "delete"
    ) {
        return Err(UsageError("unknown routine command".into()));
    }
    let mut args = argv[1..].iter();
    while let Some(arg) = args.next() {
        if arg == "--help" || arg == "-h" {
            command.help = true;
            continue;
        }
        if !arg.starts_with('-') {
            if command.id.replace(arg.clone()).is_some() {
                return Err(UsageError("too many arguments".into()));
            }
            continue;
        }
        let allowed = match arg.as_str() {
            "--routine-store" | "--working-dir" => true,
            "--name"
            | "--task"
            | "--schedule"
            | "--every"
            | "--workflow"
            | "--completion-criteria"
            | "--timezone"
            | "--deactivate-workflow-on-completion"
            | "--instruction" => action == "create",
            "--status" | "--limit" | "--output" => action == "list",
            "--note" => action == "complete",
            "--overlap-policy" | "--max-queued-runs" | "--max-concurrent-runs" => {
                matches!(action.as_str(), "create" | "set-overlap-policy")
            }
            "--clear-overlap-policy" => action == "set-overlap-policy",
            _ => false,
        };
        if !allowed {
            return Err(UsageError(format!("unknown option: {arg}")));
        }
        let value = if matches!(
            arg.as_str(),
            "--deactivate-workflow-on-completion" | "--clear-overlap-policy"
        ) {
            "true".into()
        } else {
            args.next()
                .ok_or_else(|| UsageError(format!("missing value for {arg}")))?
                .clone()
        };
        if command.options.insert(arg.clone(), value).is_some() {
            return Err(UsageError(format!("duplicate option: {arg}")));
        }
    }
    if command.help {
        return Ok(Box::new(command));
    }
    if let Some(value) = command.options.get("--output")
        && value != "json"
    {
        return Err(UsageError("--output must be json".into()));
    }
    let has = |key| command.options.contains_key(key);
    if matches!(action.as_str(), "create" | "list") == command.id.is_some() {
        return Err(UsageError("invalid routine arguments".into()));
    }
    if action == "create"
        && (!has("--name")
            || !has("--task")
            || !has("--workflow")
            || has("--schedule") == has("--every"))
    {
        return Err(UsageError(
            "create requires name, task, workflow and exactly one schedule or every".into(),
        ));
    }
    if action == "set-overlap-policy" && has("--overlap-policy") == has("--clear-overlap-policy") {
        return Err(UsageError(
            "provide exactly one overlap policy or clear flag".into(),
        ));
    }
    if let Some(value) = command.options.get("--overlap-policy")
        && !matches!(
            value.as_str(),
            "skip" | "cancelRunning" | "queue" | "concurrent"
        )
    {
        return Err(UsageError("invalid overlap policy".into()));
    }
    if let Some(value) = command.options.get("--status")
        && !matches!(
            value.to_ascii_uppercase().as_str(),
            "ACTIVE" | "DISABLED" | "COMPLETED"
        )
    {
        return Err(UsageError("invalid status".into()));
    }
    for key in ["--limit", "--max-queued-runs", "--max-concurrent-runs"] {
        if let Some(value) = command.options.get(key) {
            let number = value
                .parse::<i32>()
                .map_err(|_| UsageError(format!("invalid {key}")))?;
            if number < 1 || (key == "--limit" && number > 1000) {
                return Err(UsageError(format!("invalid {key}")));
            }
        }
    }
    Ok(Box::new(command))
}

impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(TopLevel::Routine));
                return ExitStatus::Success;
            }
            let (query, variables) = self.document();
            let working = self
                .options
                .get("--working-dir")
                .map_or_else(|| ctx.cwd.clone(), |p| resolve(&ctx.cwd, p));
            let event_root = match ctx.runtime_config() {
                Ok(cfg) => cfg.paths.event_root.clone(),
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Usage;
                }
            };
            let store = self
                .options
                .get("--routine-store")
                .map(|p| resolve(&working, p));
            match schema::run(ctx, query, variables, store.as_deref(), event_root, &self).await {
                Ok(status) => status,
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
fn resolve(base: &std::path::Path, path: &str) -> PathBuf {
    let path = PathBuf::from(path);
    if path.is_absolute() {
        path
    } else {
        base.join(path)
    }
}
const FIELDS: &str = "routineId name instruction task schedule timezone workflowName completionCriteria status createdAt updatedAt completedAt completionNote lastRunAt runCount sourceId bindingId deactivateWorkflowOnCompletion overlapPolicy maxQueuedRuns maxConcurrentRuns";
impl Command {
    fn document(&self) -> (String, Value) {
        let mut input = Map::new();
        if let Some(id) = &self.id {
            input.insert("routineId".into(), json!(id));
        }
        for (option, field) in [
            ("--name", "name"),
            ("--task", "task"),
            ("--schedule", "schedule"),
            ("--every", "every"),
            ("--workflow", "workflowName"),
            ("--completion-criteria", "completionCriteria"),
            ("--timezone", "timezone"),
            ("--instruction", "instruction"),
            ("--overlap-policy", "overlapPolicy"),
            ("--note", "note"),
            ("--status", "status"),
        ] {
            if let Some(value) = self.options.get(option) {
                input.insert(
                    field.into(),
                    json!(if option == "--status" {
                        value.to_ascii_uppercase()
                    } else {
                        value.clone()
                    }),
                );
            }
        }
        for (option, field) in [
            ("--limit", "limit"),
            ("--max-queued-runs", "maxQueuedRuns"),
            ("--max-concurrent-runs", "maxConcurrentRuns"),
        ] {
            if let Some(value) = self.options.get(option).and_then(|v| v.parse::<i32>().ok()) {
                input.insert(field.into(), json!(value));
            }
        }
        if self
            .options
            .contains_key("--deactivate-workflow-on-completion")
        {
            input.insert("deactivateWorkflowOnCompletion".into(), json!(true));
        }
        if self.action == "enable" || self.action == "disable" {
            input.insert(
                "status".into(),
                json!(if self.action == "enable" {
                    "ACTIVE"
                } else {
                    "DISABLED"
                }),
            );
        }
        match self.action.as_str() {
            "list" => (
                format!(
                    "query($input: RoutineFilter) {{ routines(filter: $input) {{ routines {{ {FIELDS} }} errors {{ code message }} }} }}"
                ),
                json!({"input": input}),
            ),
            "inspect" => (
                format!(
                    "query($id: String!) {{ routine(routineId: $id) {{ routine {{ {FIELDS} }} errors {{ code message }} }} }}"
                ),
                json!({"id": self.id}),
            ),
            action => {
                let (field, ty) = match action {
                    "create" => ("createRoutine", "CreateRoutineInput"),
                    "complete" => ("completeRoutine", "CompleteRoutineInput"),
                    "enable" | "disable" => ("setRoutineStatus", "SetRoutineStatusInput"),
                    "set-overlap-policy" => {
                        ("setRoutineOverlapPolicy", "SetRoutineOverlapPolicyInput")
                    }
                    _ => ("deleteRoutine", "DeleteRoutineInput"),
                };
                (
                    format!(
                        "mutation($input: {ty}!) {{ {field}(input: $input) {{ accepted routine {{ {FIELDS} }} diagnostics errors {{ code message }} }} }}"
                    ),
                    json!({"input": input}),
                )
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_removed_event_root_flag() {
        assert!(
            parse(
                TopLevel::Routine,
                &["list".into(), "--event-root".into(), "/tmp".into()]
            )
            .is_err()
        );
    }
}
