//! Deterministic local drone control commands.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, stores},
};
use noko_orchestrator::{
    approval::{ApprovalAuthority, ProposalDecision},
    caps::WorkflowOrigin,
    control::{ControlError, DeterministicControl},
    db,
    host::is_host_running,
    ids::{DroneId, EscalationRequestId, ProposalId},
    inbox::Inbox,
    output_ref::{AllowedTopics, OutputStore},
    state::{DroneFilter, DroneState, DroneStore, EscalationAnswer},
};
use std::{collections::BTreeMap, future::Future, io::Write, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Command {
    action: String,
    id: Option<String>,
    flags: BTreeMap<String, String>,
}

pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage:\n  noko drone list [--topic <slug>] [--status <status>] [--output text|json]\n  noko drone status <id> [--follow] [--output text|json] [--export-workflow <dir>]\n  noko drone answer <id> --request <rid> (--option <id> | --text <text>)\n  noko drone cancel <id>\n  noko drone approve <proposal-id> [--reject]"
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let action = argv
        .first()
        .ok_or_else(|| UsageError(help(TopLevel::Drone).into()))?
        .clone();
    if !["list", "status", "answer", "cancel", "approve"].contains(&action.as_str()) {
        return Err(UsageError("invalid drone action".into()));
    }
    let mut id = None;
    let mut flags = BTreeMap::new();
    let mut i = 1;
    while i < argv.len() {
        let arg = &argv[i];
        if let Some(flag) = arg.strip_prefix("--") {
            let allowed = match action.as_str() {
                "list" => ["topic", "status", "output"].contains(&flag),
                "status" => ["follow", "output", "export-workflow"].contains(&flag),
                "answer" => ["request", "option", "text"].contains(&flag),
                "approve" => flag == "reject",
                _ => false,
            };
            if !allowed || flags.contains_key(flag) {
                return Err(UsageError(format!("invalid flag: {arg}")));
            }
            let value = if flag == "follow" || flag == "reject" {
                "true".to_owned()
            } else {
                i += 1;
                argv.get(i)
                    .filter(|s| !s.starts_with("--"))
                    .ok_or_else(|| UsageError(format!("missing value for {arg}")))?
                    .clone()
            };
            flags.insert(flag.to_owned(), value);
        } else if id.replace(arg.clone()).is_some() {
            return Err(UsageError("too many arguments".into()));
        }
        i += 1;
    }
    if (action == "list") != id.is_none() {
        return Err(UsageError("invalid drone arguments".into()));
    }
    if action == "answer"
        && (!flags.contains_key("request")
            || flags.contains_key("option") == flags.contains_key("text"))
    {
        return Err(UsageError(
            "answer requires --request and exactly one of --option or --text".into(),
        ));
    }
    if flags
        .get("output")
        .is_some_and(|v| v != "json" && v != "text")
    {
        return Err(UsageError("invalid output format".into()));
    }
    if let Some(status) = flags.get("status") {
        states(status)?;
    }
    Ok(Box::new(Command { action, id, flags }))
}
fn states(s: &str) -> Result<Vec<DroneState>, UsageError> {
    use DroneState::*;
    Ok(match s {
        "queued" => vec![Queued, Starting],
        "running" => vec![Running],
        "waiting" => vec![WaitingUser],
        "stalled" => vec![Stalled],
        "disconnected" => vec![Disconnected],
        "completed" => vec![Completed],
        "failed" => vec![FailedStalled, FailedError],
        "cancelled" => vec![Cancelled],
        _ => return Err(UsageError("invalid drone status".into())),
    })
}
enum CommandError {
    Usage(String),
    Failure(String),
}
impl From<String> for CommandError {
    fn from(message: String) -> Self {
        Self::Failure(message)
    }
}
impl From<&str> for CommandError {
    fn from(message: &str) -> Self {
        Self::Failure(message.to_owned())
    }
}
impl Command {
    fn run(&self, ctx: &Composition, cancel: CancellationToken) -> Result<(), CommandError> {
        let clock = ctx.clock();
        let path = ctx.app_root.join("bot/orchestrator.sqlite");
        let open = || db::open(&path, clock.as_ref()).map_err(|e| e.to_string());
        let inbox = Inbox::new(open()?, clock.clone()).map_err(|e| e.to_string())?;
        let tasks = stores::open_tasks(ctx).map_err(|e| e.to_string())?;
        let store = DroneStore::new(open()?, clock.clone(), ctx.redactor());
        let approval = ApprovalAuthority::new(open()?, clock.as_ref(), ctx.redactor());
        let mut control = DeterministicControl::new(
            store,
            &inbox,
            approval,
            &tasks,
            clock.as_ref(),
            open()?,
            None,
        );
        let value = |name: &str| self.flags.get(name).map(String::as_str);
        match self.action.as_str() {
            "list" => {
                let topic = value("topic")
                    .map(|s| {
                        noko_tasks::TopicId::new(if s.starts_with("topic:") {
                            s.to_owned()
                        } else {
                            format!("topic:{s}")
                        })
                    })
                    .transpose()
                    .map_err(|e| e.to_string())?;
                let filter = DroneFilter {
                    topic,
                    states: value("status")
                        .map(states)
                        .transpose()
                        .map_err(|e| e.to_string())?
                        .unwrap_or_default(),
                };
                let records = control.list_drones(&filter).map_err(|e| e.to_string())?;
                if value("output") == Some("json") {
                    let mut json = serde_json::json!({"drones": records});
                    json.sort_all_objects();
                    println!("{json}");
                } else {
                    for r in records {
                        println!("{} {:?} {}", r.id, r.state, r.topic);
                    }
                }
            }
            "status" => {
                let id: DroneId = self
                    .id
                    .as_deref()
                    .unwrap_or_default()
                    .parse::<DroneId>()
                    .map_err(|e| e.to_string())?;
                let mut exported = false;
                loop {
                    let status = tokio::runtime::Handle::current()
                        .block_on(control.drone_status(id))
                        .map_err(|e| e.to_string())?;
                    if let Some(dir) = value("export-workflow").filter(|_| !exported) {
                        if status.record.origin != WorkflowOrigin::Generated {
                            return Err(
                                "workflow export is only available for generated workflows".into(),
                            );
                        }
                        let source = ctx
                            .app_root
                            .join("drones")
                            .join(id.to_string())
                            .join("attempts")
                            .join(status.record.attempt.to_string())
                            .join("workflow/workflow.json");
                        let dest = std::path::Path::new(dir).join("generated");
                        std::fs::create_dir_all(&dest).map_err(|e| e.to_string())?;
                        std::fs::copy(source, dest.join("workflow.json"))
                            .map_err(|e| e.to_string())?;
                        exported = true;
                    }
                    if value("follow").is_none() {
                        if value("output") == Some("json") {
                            let mut json = serde_json::json!({"record": status.record, "latest_progress": status.latest_progress.map(|p| serde_json::json!({"seq":p.seq,"step":p.step,"elapsed_ms":p.elapsed_ms})), "pending_escalations": status.pending_escalations, "receipt": status.receipt, "output_ref": status.output_ref});
                            json.sort_all_objects();
                            println!("{json}");
                        } else {
                            println!("Drone: {}", status.record.id);
                            println!("Topic: {}", status.record.topic);
                            println!("Status: {:?}", status.record.state);
                            println!("Attempt: {}", status.record.attempt);
                            println!("Pending escalations: {}", status.pending_escalations.len());
                            if let Some(output) = status.output_ref {
                                println!("Output: {output}");
                            }
                        }
                        return Ok(());
                    }
                    if status.record.state.is_terminal() {
                        if let Some(output) = status.output_ref {
                            let outputs =
                                OutputStore::open_with_clock(&ctx.app_root, open()?, clock.clone())
                                    .map_err(|e| e.to_string())?;
                            outputs
                                .resolve_authorized(&AllowedTopics::All, output)
                                .map_err(|e| e.to_string())?
                                .ok_or("output not found")?;
                            let mut offset = 0;
                            loop {
                                let bytes = outputs
                                    .read_range(output, offset, 65536)
                                    .map_err(|e| e.to_string())?;
                                if bytes.is_empty() {
                                    break;
                                }
                                std::io::stdout()
                                    .write_all(&bytes)
                                    .map_err(|e| e.to_string())?;
                                offset += bytes.len() as u64;
                            }
                        }
                        return Ok(());
                    }
                    if cancel.is_cancelled() {
                        return Err("cancelled".into());
                    }
                    std::thread::sleep(std::time::Duration::from_millis(250));
                }
            }
            "answer" | "cancel" => {
                if !is_host_running(&ctx.app_root).map_err(|e| e.to_string())? {
                    return Err("no Main Bot host is running".into());
                }
                let id = self
                    .id
                    .as_deref()
                    .unwrap_or_default()
                    .parse::<DroneId>()
                    .map_err(|e| e.to_string())?;
                if self.action == "cancel" {
                    control.cancel(id).map_err(|e| e.to_string())?;
                } else {
                    let req = value("request")
                        .unwrap_or_default()
                        .parse::<EscalationRequestId>()
                        .map_err(|e| e.to_string())?;
                    control
                        .answer(
                            id,
                            req,
                            if let Some(option) = value("option") {
                                EscalationAnswer::OptionId(option.into())
                            } else {
                                EscalationAnswer::Text(value("text").unwrap_or_default().into())
                            },
                        )
                        .map_err(|e| match e {
                            ControlError::InvalidOption(_) => CommandError::Usage(e.to_string()),
                            _ => CommandError::Failure(e.to_string()),
                        })?;
                }
            }
            "approve" => {
                let id = self
                    .id
                    .as_deref()
                    .unwrap_or_default()
                    .parse::<ProposalId>()
                    .map_err(|e| e.to_string())?;
                let decision = if value("reject").is_some() {
                    ProposalDecision::Reject
                } else {
                    ProposalDecision::Approve
                };
                control.approve(id, decision).map_err(|e| e.to_string())?;
            }
            _ => return Err("invalid drone action".into()),
        }
        Ok(())
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match tokio::task::block_in_place(|| self.run(ctx, cancel)) {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    let (usage, message) = match e {
                        CommandError::Usage(message) => (true, message),
                        CommandError::Failure(message) => (false, message),
                    };
                    eprintln!(
                        "{}",
                        ctx.redactor()
                            .redact_str(&message)
                            .replace(['\n', '\r'], " ")
                    );
                    if usage {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    }
                }
            }
        })
    }
}
