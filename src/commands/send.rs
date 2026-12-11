//! Submit an instruction to the local bot host.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_orchestrator::{
    db,
    ids::DroneId,
    inbox::{InboxCommand, Placement, SendInstruction},
    output_ref::{AllowedTopics, OutputStore},
    state::{DroneState, DroneStore},
};
use std::{
    collections::BTreeMap,
    future::Future,
    io::{IsTerminal, Write},
    pin::Pin,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

struct Command {
    instruction: String,
    flags: BTreeMap<String, String>,
    after: Vec<DroneId>,
}
pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko send <instruction> [--topic <slug>] [--detach] [--local | --node <env>] [--workflow <id>] [--after <drone-id>]... [--working-dir <dir>] [--output text|json|jsonl]"
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut iter = argv.iter();
    let instruction = iter
        .next()
        .filter(|v| !v.starts_with('-'))
        .ok_or_else(|| UsageError(help(TopLevel::Send).into()))?
        .clone();
    let mut flags = BTreeMap::new();
    let mut after = Vec::new();
    while let Some(arg) = iter.next() {
        let key = arg
            .strip_prefix("--")
            .ok_or_else(|| UsageError(format!("invalid argument: {arg}")))?;
        if ![
            "topic",
            "detach",
            "local",
            "node",
            "workflow",
            "after",
            "working-dir",
            "output",
        ]
        .contains(&key)
            || (key != "after" && flags.contains_key(key))
        {
            return Err(UsageError(format!("invalid flag: {arg}")));
        }
        let value = if ["detach", "local"].contains(&key) {
            "true".to_owned()
        } else {
            iter.next()
                .filter(|v| !v.starts_with("--"))
                .ok_or_else(|| UsageError(format!("missing value for {arg}")))?
                .clone()
        };
        if key == "after" {
            after.push(
                value
                    .parse::<DroneId>()
                    .map_err(|e| UsageError(e.to_string()))?,
            );
        } else {
            flags.insert(key.to_owned(), value);
        }
    }
    if after.len() > 8 {
        return Err(UsageError(
            "at most eight --after values are allowed".into(),
        ));
    }
    if flags.contains_key("local") && flags.contains_key("node") {
        return Err(UsageError(
            "--local and --node are mutually exclusive".into(),
        ));
    }
    if flags
        .get("output")
        .is_some_and(|v| !["text", "json", "jsonl"].contains(&v.as_str()))
    {
        return Err(UsageError("invalid output format".into()));
    }
    Ok(Box::new(Command {
        instruction,
        flags,
        after,
    }))
}
impl Command {
    async fn run(&self, ctx: &Composition, cancel: &CancellationToken) -> Result<(), String> {
        if ctx
            .env
            .get("NOKO_SEND_READY_NOTIFY")
            .is_some_and(|v| v == "1")
        {
            eprintln!("noko send ready");
        }
        let flag = |k: &str| self.flags.get(k).map(String::as_str);
        let detach = flag("detach").is_some();
        if detach && !crate::composition::bots::persistent_host(ctx)? {
            return Err("detach requires a persistent host".into());
        }
        let placement = if flag("local").is_some() {
            Placement::Local
        } else if let Some(node) = flag("node") {
            Placement::Node(node.into())
        } else {
            Placement::Auto
        };
        let topic = flag("topic")
            .map(|v| {
                noko_tasks::TopicId::new(if v.starts_with("topic:") {
                    v.into()
                } else {
                    format!("topic:{v}")
                })
            })
            .transpose()
            .map_err(|e| e.to_string())?;
        let cmd = InboxCommand::Send(SendInstruction {
            text: self.instruction.clone(),
            topic,
            workflow_hint: flag("workflow").map(str::to_owned),
            after: self.after.clone(),
            placement,
            detach,
            cwd: flag("working-dir").map(Into::into),
        });
        let (mut result, mut owned_host) = super::research::submit_owned(ctx, cmd, cancel).await?;
        if detach && owned_host.is_some() {
            return Err("detach requires a persistent host".into());
        }
        if let Some(proposal) = result.get("proposal_id").and_then(|p| p.as_str()) {
            if !std::io::stdin().is_terminal() {
                return Err(format!("approval required: {proposal}"));
            }
            eprintln!("Approval required: {}", result["preview"]);
            eprint!("Approve? [y/N] ");
            std::io::stderr().flush().map_err(|e| e.to_string())?;
            let mut answer = String::new();
            std::io::stdin()
                .read_line(&mut answer)
                .map_err(|e| e.to_string())?;
            if !answer.trim().eq_ignore_ascii_case("y") {
                return Err(format!("approval declined: {proposal}"));
            }
            let proposal_id = proposal
                .parse::<noko_orchestrator::ids::ProposalId>()
                .map_err(|e| e.to_string())?;
            let clock = ctx.clock();
            let open = || {
                db::open(
                    &ctx.app_root.join("bot/orchestrator.sqlite"),
                    clock.as_ref(),
                )
                .map_err(|e| e.to_string())
            };
            {
                let mut authority = noko_orchestrator::approval::ApprovalAuthority::new(
                    open()?,
                    clock.as_ref(),
                    ctx.redactor(),
                );
                authority
                    .decide(
                        proposal_id,
                        noko_orchestrator::approval::ProposalDecision::Approve,
                        clock.now(),
                    )
                    .map_err(|e| e.to_string())?;
            }
            let continuation_cancel = if owned_host.is_some() {
                CancellationToken::new()
            } else {
                cancel.clone()
            };
            result = super::research::submit(
                ctx,
                InboxCommand::ContinueApproved {
                    proposal: proposal_id,
                },
                &continuation_cancel,
            )
            .await?;
        }
        if let Some(thread) = result.get("thread_ref").and_then(|v| v.as_str()) {
            eprintln!("Thread: {thread}");
            let thread = thread
                .parse()
                .map_err(|e: noko_orchestrator::ids::InvalidId| e.to_string())?;
            let answer = super::research::submit(
                ctx,
                InboxCommand::Research {
                    question: self.instruction.clone(),
                    topic: None,
                    thread: Some(thread),
                },
                cancel,
            )
            .await?;
            if flag("output").unwrap_or("text") == "text" {
                print!("{}", answer["answer_markdown"].as_str().unwrap_or_default());
            } else if flag("output") == Some("jsonl") {
                println!(
                    "{}",
                    sorted(serde_json::json!({"type":"research", "data":answer}))
                );
            } else {
                println!("{}", sorted(answer));
            }
            return Ok(());
        }
        let id = result
            .get("drone_id")
            .and_then(|v| v.as_str())
            .ok_or("host did not return a drone id")?
            .parse::<DroneId>()
            .map_err(|e| e.to_string())?;
        let output = flag("output").unwrap_or("text");
        if detach {
            print_detached(ctx, &result, id, output)?;
            return Ok(());
        }
        if output == "jsonl" {
            println!(
                "{}",
                sorted(serde_json::json!({"type":"routing", "data": result}))
            );
        } else {
            eprintln!("Drone: {id}");
        }
        let clock = ctx.clock();
        let open = || {
            db::open(
                &ctx.app_root.join("bot/orchestrator.sqlite"),
                clock.as_ref(),
            )
            .map_err(|e| e.to_string())
        };
        let store = DroneStore::new(open()?, clock.clone(), ctx.redactor());
        let mut notified = std::collections::HashSet::new();
        let mut previous_state = None;
        loop {
            let mut record = store
                .get(id)
                .map_err(|e| e.to_string())?
                .ok_or("drone not found")?;
            if previous_state.as_ref() != Some(&record.state) {
                if output == "jsonl" {
                    println!(
                        "{}",
                        sorted(
                            serde_json::json!({"type":"progress", "drone_id":id, "state":record.state})
                        )
                    );
                } else if output == "text" {
                    eprintln!("Progress: {:?}", record.state);
                }
                previous_state = Some(record.state);
            }
            if owned_host.as_ref().is_some_and(|host| host.is_finished())
                && !record.state.is_terminal()
            {
                record = store
                    .get(id)
                    .map_err(|e| e.to_string())?
                    .ok_or("drone not found")?;
                if !record.state.is_terminal() {
                    let host = owned_host.take().ok_or("host disappeared")?;
                    let detail = host.join().await.err().map(|e| format!(": {e}"));
                    return Err(format!(
                        "bot host stopped before drone completed{}",
                        detail.unwrap_or_default()
                    ));
                }
            }
            if record.state.is_terminal() {
                if record.state != DroneState::Completed {
                    return Err(format!("drone {id} ended: {:?}", record.state));
                }
                // The host consumes completion receipts itself, so resolve the committed
                // output without issuing (and consuming) a second receipt.
                let reference = match record.output_ref {
                    Some(reference) => Some(reference),
                    None => {
                        let db = open()?;
                        let attempt = u64::from(record.attempt).to_string();
                        let mut query = db.connection().prepare(
                            "SELECT ref_id FROM outputs WHERE drone=?1 AND attempt=CAST(?2 AS INTEGER)",
                        ).map_err(|e| e.to_string())?;
                        let mut rows = query
                            .query([id.to_string(), attempt])
                            .map_err(|e| e.to_string())?;
                        let value: Option<String> = rows
                            .next()
                            .map_err(|e| e.to_string())?
                            .map(|row| row.get(0))
                            .transpose()
                            .map_err(|e| e.to_string())?;
                        value
                            .map(|value| value.parse())
                            .transpose()
                            .map_err(|e: noko_orchestrator::ids::InvalidId| e.to_string())?
                    }
                };
                if let Some(reference) = reference {
                    let outputs =
                        OutputStore::open_with_clock(&ctx.app_root, open()?, clock.clone())
                            .map_err(|e| e.to_string())?;
                    outputs
                        .resolve_authorized(&AllowedTopics::All, reference)
                        .map_err(|e| e.to_string())?
                        .ok_or("output not found")?;
                    let mut offset = 0;
                    let mut body = Vec::new();
                    loop {
                        let bytes = outputs
                            .read_range(reference, offset, 65536)
                            .map_err(|e| e.to_string())?;
                        if bytes.is_empty() {
                            break;
                        }
                        offset += bytes.len() as u64;
                        match output {
                            "text" => std::io::stdout()
                                .write_all(&bytes)
                                .map_err(|e| e.to_string())?,
                            _ => body.extend(bytes),
                        }
                    }
                    match output {
                        "json" => println!(
                            "{}",
                            sorted(
                                serde_json::json!({"drone_id":id,"output":String::from_utf8_lossy(&body)})
                            )
                        ),
                        "jsonl" => println!(
                            "{}",
                            sorted(
                                serde_json::json!({"type":"output","body":String::from_utf8_lossy(&body)})
                            )
                        ),
                        _ => {}
                    }
                }
                if output == "jsonl" {
                    println!(
                        "{}",
                        sorted(serde_json::json!({"type":"completed", "drone_id":id}))
                    );
                }
                if let Some(host) = owned_host.take() {
                    host.join().await.map_err(|e| e.to_string())?;
                }
                return Ok(());
            }
            if record.state == DroneState::WaitingUser {
                let pending = pending_escalations(ctx, id)?;
                for escalation in pending {
                    let request = escalation.request_id.clone();
                    if !notified.insert(request.to_string()) {
                        continue;
                    }
                    if output == "jsonl" {
                        println!(
                            "{}",
                            sorted(
                                serde_json::json!({"type":"escalation", "drone_id":id, "request_id":request, "kind":escalation.kind})
                            )
                        );
                    }
                    eprintln!("Escalation: {:?}", escalation.kind);
                    if !std::io::stdin().is_terminal() {
                        eprintln!(
                            "Answer with: noko drone answer {id} --request {request} --text <answer>"
                        );
                        continue;
                    }
                    eprint!("Answer: ");
                    std::io::stderr().flush().map_err(|e| e.to_string())?;
                    let mut answer = String::new();
                    std::io::stdin()
                        .read_line(&mut answer)
                        .map_err(|e| e.to_string())?;
                    super::research::submit(
                        ctx,
                        InboxCommand::Answer {
                            drone: id,
                            request_id: request,
                            answer: noko_orchestrator::inbox::InboxAnswer::Legacy(
                                answer.trim().into(),
                            ),
                        },
                        cancel,
                    )
                    .await?;
                }
            }
            tokio::select! {
                _ = cancel.cancelled() => {
                    let ephemeral = owned_host.is_some();
                    if ephemeral {
                        let cleanup = async move {
                            let grace = CancellationToken::new();
                            let _ = super::research::submit(ctx, InboxCommand::Cancel { drone:id }, &grace).await;
                            loop {
                                if store.get(id).map_err(|e| e.to_string())?.is_some_and(|r| r.state.is_terminal()) { break; }
                                if owned_host.as_ref().is_some_and(|host| host.is_finished()) { break; }
                                tokio::time::sleep(Duration::from_millis(100)).await;
                            }
                            if let Some(host) = owned_host.take() {
                                let _ = host.join().await;
                            }
                            Ok::<(), String>(())
                        };
                        let _ = tokio::time::timeout(Duration::from_secs(5), cleanup).await;
                    }
                    if !ephemeral {
                        print_detached(ctx, &result, id, output)?;
                        return Ok(());
                    }
                    return Err(format!("interrupted; drone {id}"));
                },
                _ = tokio::time::sleep(Duration::from_millis(100)) => {}
            }
        }
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            match self.run(ctx, &cancel).await {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    if self.flags.get("output").is_some_and(|v| v == "jsonl") {
                        println!(
                            "{}",
                            sorted(
                                serde_json::json!({"type":"error", "message":ctx.redactor().redact_str(&e)})
                            )
                        );
                    }
                    eprintln!("{}", ctx.redactor().redact_str(&e));
                    ExitStatus::Failure
                }
            }
        })
    }
}

fn pending_escalations(
    ctx: &Composition,
    id: DroneId,
) -> Result<Vec<noko_orchestrator::state::EscalationRecord>, String> {
    let clock = ctx.clock();
    let open = || {
        db::open(
            &ctx.app_root.join("bot/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .map_err(|e| e.to_string())
    };
    let inbox =
        noko_orchestrator::inbox::Inbox::new(open()?, clock.clone()).map_err(|e| e.to_string())?;
    let tasks = crate::composition::stores::open_tasks(ctx).map_err(|e| e.to_string())?;
    let authority = noko_orchestrator::approval::ApprovalAuthority::new(
        open()?,
        clock.as_ref(),
        ctx.redactor(),
    );
    let control = noko_orchestrator::control::DeterministicControl::new(
        DroneStore::new(open()?, clock.clone(), ctx.redactor()),
        &inbox,
        authority,
        &tasks,
        clock.as_ref(),
        open()?,
        None,
    );
    tokio::task::block_in_place(|| {
        tokio::runtime::Handle::current().block_on(control.drone_status(id))
    })
    .map(|status| status.pending_escalations)
    .map_err(|e| e.to_string())
}

fn print_detached(
    ctx: &Composition,
    result: &serde_json::Value,
    id: DroneId,
    output: &str,
) -> Result<(), String> {
    use noko_bot::store::BotStore;
    let clock = ctx.clock();
    let db = noko_bot::schema::open(&ctx.app_root.join("bot/bot.sqlite"), clock.as_ref())
        .map_err(|e| e.to_string())?;
    let bots = noko_bot::store::SqliteBotStore::new(db, clock.clone());
    let bot = bots
        .get_by_kind(noko_bot::ids::BotKind::Main)
        .map_err(|e| e.to_string())?
        .ok_or("main bot not found")?;
    let db = db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .map_err(|e| e.to_string())?;
    let drone = DroneStore::new(db, clock, ctx.redactor())
        .get(id)
        .map_err(|e| e.to_string())?
        .ok_or("drone not found")?;
    let node = match drone.placement {
        noko_orchestrator::state::Placement::Local => "local".to_owned(),
        noko_orchestrator::state::Placement::Remote { env_id } => env_id,
    };
    let receipt = sorted(
        serde_json::json!({"bot_id":bot.id, "topic":result["topic"], "drone_id":id, "placement_node":node}),
    );
    match output {
        "json" => println!("{receipt}"),
        "jsonl" => println!(
            "{}",
            sorted(serde_json::json!({"type":"detached", "data":receipt}))
        ),
        _ => println!(
            "bot_id: {}\ntopic: {}\ndrone_id: {}\nplacement_node: {}",
            bot.id, drone.topic, id, node
        ),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::sorted;

    #[test]
    fn send_wire_values_sort_nested_objects() {
        let value = serde_json::json!({"type": "routing", "data": {"z": 1, "a": {"z": 2, "a": 3}}});
        assert_eq!(
            sorted(value).to_string(),
            r#"{"data":{"a":{"a":3,"z":2},"z":1},"type":"routing"}"#
        );
    }
}
