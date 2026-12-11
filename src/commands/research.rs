//! Research conversations through the local bot host.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, bots},
};
use noko_orchestrator::{
    db,
    ids::ThreadRef,
    inbox::{Inbox, InboxCommand, InboxStatus},
    knowledge_bot::ResearchThreadStore,
};
use std::{collections::BTreeMap, future::Future, pin::Pin, time::Duration};
use tokio_util::sync::CancellationToken;

struct Command {
    action: String,
    argument: String,
    flags: BTreeMap<String, String>,
}
pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko research [ask] <question> [--topic <slug>] [--thread <ref>] [--output text|json|jsonl]\n       noko research show <thread> [--output text|json|jsonl]\n       noko research close <thread>\n       noko research promote <thread> --title <title>"
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut iter = argv.iter().peekable();
    let action = match iter.peek().map(|s| s.as_str()) {
        Some("ask" | "show" | "close" | "promote") => iter.next().cloned().unwrap_or_default(),
        _ => "ask".into(),
    };
    let argument = iter
        .next()
        .filter(|s| !s.starts_with('-'))
        .ok_or_else(|| UsageError("missing research argument".into()))?
        .clone();
    let mut flags = BTreeMap::new();
    while let Some(arg) = iter.next() {
        let key = arg
            .strip_prefix("--")
            .ok_or_else(|| UsageError(format!("invalid argument: {arg}")))?;
        let allowed = match action.as_str() {
            "ask" => ["topic", "thread", "output"].contains(&key),
            "show" => key == "output",
            "promote" => key == "title",
            _ => false,
        };
        if !allowed || flags.contains_key(key) {
            return Err(UsageError(format!("invalid flag: {arg}")));
        }
        let value = iter
            .next()
            .filter(|s| !s.starts_with("--"))
            .ok_or_else(|| UsageError(format!("missing value for {arg}")))?;
        flags.insert(key.to_owned(), value.clone());
    }
    if action == "promote" && !flags.contains_key("title") {
        return Err(UsageError("promote requires --title".into()));
    }
    if flags
        .get("output")
        .is_some_and(|v| !["text", "json", "jsonl"].contains(&v.as_str()))
    {
        return Err(UsageError("invalid output format".into()));
    }
    Ok(Box::new(Command {
        action,
        argument,
        flags,
    }))
}
pub(super) async fn submit(
    ctx: &Composition,
    cmd: InboxCommand,
    cancel: &CancellationToken,
) -> Result<serde_json::Value, String> {
    let (result, host) = submit_owned(ctx, cmd, cancel).await?;
    if let Some(host) = host {
        host.join().await.map_err(|e| e.to_string())?;
    }
    Ok(result)
}
pub(super) async fn submit_owned(
    ctx: &Composition,
    cmd: InboxCommand,
    cancel: &CancellationToken,
) -> Result<(serde_json::Value, Option<bots::BotHostHandle>), String> {
    let is_send = matches!(&cmd, InboxCommand::Send(_));
    let (id, host) = bots::submit_or_host(ctx, cmd)
        .await
        .map_err(|e| e.to_string())?;
    let clock = ctx.clock();
    let db = db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .map_err(|e| e.to_string())?;
    let inbox = Inbox::new(db, clock).map_err(|e| e.to_string())?;
    wait_for_receipt(&inbox, id, host, is_send, cancel).await
}

async fn wait_for_receipt(
    inbox: &Inbox,
    id: noko_orchestrator::ids::InboxId,
    mut host: Option<bots::BotHostHandle>,
    is_send: bool,
    cancel: &CancellationToken,
) -> Result<(serde_json::Value, Option<bots::BotHostHandle>), String> {
    let mut cancellation_deadline = None;
    loop {
        match inbox
            .get(id)
            .map_err(|e| e.to_string())?
            .ok_or("inbox entry not found")?
            .status
        {
            InboxStatus::Done { result_json } => return Ok((result_json, host)),
            InboxStatus::Failed { error } => return Err(error),
            _ => {}
        }
        if host.as_ref().is_some_and(bots::BotHostHandle::is_finished) {
            // Re-read after observing completion: the receipt may have been
            // committed between the preceding read and the liveness check.
            match inbox
                .get(id)
                .map_err(|e| e.to_string())?
                .ok_or("inbox entry not found")?
                .status
            {
                InboxStatus::Done { result_json } => return Ok((result_json, host)),
                InboxStatus::Failed { error } => return Err(error),
                _ => {}
            }
            let stopped = host.take().ok_or("host disappeared")?;
            let detail = stopped.join().await.err().map(|e| format!(": {e}"));
            return Err(format!(
                "bot host stopped before inbox receipt{}",
                detail.unwrap_or_default()
            ));
        }
        // Allow a short grace period to discover and cancel a dispatched drone.
        if is_send && host.is_some() {
            if cancel.is_cancelled() {
                let deadline = cancellation_deadline
                    .get_or_insert_with(|| tokio::time::Instant::now() + Duration::from_secs(5));
                if tokio::time::Instant::now() >= *deadline {
                    return Err("cancelled while waiting for inbox receipt".into());
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        } else {
            tokio::select! { _ = cancel.cancelled() => return Err("cancelled".into()), _ = tokio::time::sleep(Duration::from_millis(100)) => {} }
        }
    }
}
impl Command {
    async fn run(&self, ctx: &Composition, cancel: &CancellationToken) -> Result<(), String> {
        let value = |k: &str| self.flags.get(k).map(String::as_str);
        if self.action == "show" {
            let id = self
                .argument
                .parse::<ThreadRef>()
                .map_err(|e| e.to_string())?;
            let clock = ctx.clock();
            let db = db::open(
                &ctx.app_root.join("bot/orchestrator.sqlite"),
                clock.as_ref(),
            )
            .map_err(|e| e.to_string())?;
            let store =
                ResearchThreadStore::new(db, clock, ctx.redactor()).map_err(|e| e.to_string())?;
            let thread = store
                .get(id)
                .map_err(|e| e.to_string())?
                .ok_or("research thread not found")?;
            let turns = store.turns(id).map_err(|e| e.to_string())?;
            let output = serde_json::json!({"thread_ref": id, "topic": thread.topic, "status": format!("{:?}", thread.status), "created_at":thread.created_at, "closed_at":thread.closed_at, "turns":turns.iter().map(|t| serde_json::json!({"seq":t.seq,"role":format!("{:?}",t.role),"text":t.text,"cited_doc_keys":t.cited_doc_keys,"drone_id":t.drone_id})).collect::<Vec<_>>()});
            if value("output").unwrap_or("text") == "text" {
                for turn in turns {
                    println!("{:?}: {}", turn.role, turn.text);
                }
            } else {
                println!("{output}");
            }
            return Ok(());
        }
        let thread = |s: &str| s.parse::<ThreadRef>().map_err(|e| e.to_string());
        let cmd = match self.action.as_str() {
            "ask" => InboxCommand::Research {
                question: self.argument.clone(),
                topic: value("topic")
                    .map(|v| {
                        noko_tasks::TopicId::new(if v.starts_with("topic:") {
                            v.to_owned()
                        } else {
                            format!("topic:{v}")
                        })
                    })
                    .transpose()
                    .map_err(|e| e.to_string())?,
                thread: value("thread").map(thread).transpose()?,
            },
            "close" => InboxCommand::ResearchClose {
                thread: thread(&self.argument)?,
            },
            "promote" => InboxCommand::ResearchPromote {
                thread: thread(&self.argument)?,
                title: value("title").unwrap_or_default().into(),
            },
            _ => return Err("invalid action".into()),
        };
        let result = submit(ctx, cmd, cancel).await?;
        if value("output").unwrap_or("text") != "text" {
            println!("{result}");
        } else if self.action == "ask" {
            eprintln!(
                "Thread: {}",
                result["thread_ref"].as_str().unwrap_or_default()
            );
            println!("{}", result["answer_markdown"].as_str().unwrap_or_default());
        } else {
            println!(
                "{}",
                result[if self.action == "close" {
                    "note_id"
                } else {
                    "work_item_id"
                }]
                .as_str()
                .unwrap_or_default()
            );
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
            match self.run(ctx, &cancel).await {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!("{}", ctx.redactor().redact_str(&e));
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn send_fails_when_host_stops_before_receipt() {
        let dir = tempfile::Builder::new()
            .prefix("nk-")
            .tempdir_in("/tmp")
            .unwrap();
        use std::os::unix::fs::PermissionsExt;
        let root = dir.path().canonicalize().unwrap().join("private");
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let clock = std::sync::Arc::new(noko_clock::SystemClock);
        let db = db::open(&root.join("orchestrator.sqlite"), clock.as_ref()).unwrap();
        let inbox = Inbox::new(db, clock).unwrap();
        let command = InboxCommand::Send(noko_orchestrator::inbox::SendInstruction {
            text: "test".into(),
            topic: None,
            workflow_hint: None,
            after: vec![],
            placement: noko_orchestrator::inbox::Placement::Local,
            detach: false,
            cwd: None,
        });
        let id = inbox.submit("host-failure", &command).unwrap();
        let host = bots::BotHostHandle::failed_for_test();
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            wait_for_receipt(&inbox, id, Some(host), true, &CancellationToken::new()),
        )
        .await
        .unwrap();
        let error = match result {
            Ok(_) => panic!("missing receipt accepted"),
            Err(error) => error,
        };
        assert!(
            error.contains("bot host stopped before inbox receipt"),
            "{error}"
        );
        assert!(error.contains("simulated host failure"), "{error}");
    }
}
