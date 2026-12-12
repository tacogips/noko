use super::Command;
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_session::SessionId;
use std::path::Path;
use tokio_util::sync::CancellationToken;

pub(super) async fn run(
    command: &Command,
    ctx: &Composition,
    cancel: CancellationToken,
) -> ExitStatus {
    let result = async {
        if command.positional.len() != 1 {
            return Err("expected one session id".to_owned());
        }
        let id = SessionId::new(command.positional[0].clone()).map_err(|e| e.to_string())?;
        let store = LocalSessionStore::open(command.value("session-store").map(Path::new), ctx)
            .map_err(|e| e.to_string())?;
        let owner = crate::composition::session_store::local_session_owner_id();
        let (workflow, snapshot) = store
            .store
            .try_load_owned_snapshot(&id, &owner)
            .map_err(|e| e.to_string())?
            .ok_or("session not found")?;
        // Check retirement before parsing or executing the workflow, so this
        // condition has the same user-facing error regardless of the workflow.
        // Execution acquires its own lock again and rechecks retirement.
        check_not_retired(&store, &id)?;
        if command.options.contains_key("cancel-interrupted") {
            if command.options.contains_key("acknowledge-interrupted") {
                return Err(
                    "--cancel-interrupted and --acknowledge-interrupted are mutually exclusive"
                        .into(),
                );
            }
            return cancel_interrupted(&store, &id, &owner, command.value("output"));
        }
        if let Some(reply) = super::terminal::answer(&snapshot) {
            return Ok(super::terminal::print(
                &reply,
                command.value("output") == Some("json"),
            ));
        }
        let mut args = vec![workflow, "--resume-session-id".into(), id.to_string()];
        for name in [
            "max-steps",
            "scope",
            "workflow-definition-dir",
            "output",
            "session-store",
            "mock-scenario",
        ] {
            if let Some(value) = command.value(name) {
                args.extend([format!("--{name}"), value.to_owned()]);
            }
        }
        if command.options.contains_key("retry-failed-step") {
            args.push("--retry-failed-step".into());
        }
        for value in command
            .options
            .get("acknowledge-interrupted")
            .into_iter()
            .flatten()
        {
            args.extend(["--acknowledge-interrupted".into(), value.clone()]);
        }
        let invocation =
            crate::commands::run::parse(TopLevel::Run, &args).map_err(|e| e.to_string())?;
        Ok::<_, String>(invocation.execute(ctx, cancel).await)
    }
    .await;
    match result {
        Ok(status) => status,
        Err(error) => {
            eprintln!("{error}");
            ExitStatus::Failure
        }
    }
}

/// End a run that a stopped process left running. The execution lock proves
/// that nothing drives it; no workflow source is needed.
fn cancel_interrupted(
    store: &LocalSessionStore,
    id: &SessionId,
    owner: &str,
    output: Option<&str>,
) -> Result<ExitStatus, String> {
    let _lock = store
        .locks
        .acquire(id.as_str(), false)
        .map_err(|error| format!("cannot cancel session: {error}"))?;
    store
        .store
        .cancel_orphaned_run(id, owner, chrono::Utc::now())
        .map_err(|_| "cannot cancel session: it is not an interrupted running run".to_owned())?;
    if output == Some("json") {
        let mut output = serde_json::json!({"sessionId": id.as_str(), "status": "cancelled"});
        output.sort_all_objects();
        println!("{output}");
    } else {
        println!("session {} is cancelled", id.as_str());
    }
    Ok(ExitStatus::Success)
}

/// Refuse a session whose messages were retired. The lock is released again:
/// execution acquires its own and rechecks.
pub(super) fn check_not_retired(store: &LocalSessionStore, id: &SessionId) -> Result<(), String> {
    store
        .locks
        .acquire(id.as_str(), false)
        .map(drop)
        .map_err(|error| {
            if matches!(
                error,
                noko_retention::exec_lock::ExecutionLockError::MessagesRetired
            ) {
                "cannot resume session: session messages have been retired".to_owned()
            } else {
                error.to_string()
            }
        })
}
