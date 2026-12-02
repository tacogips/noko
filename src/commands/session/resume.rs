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
        let (workflow, _) = store
            .store
            .try_load_owned_snapshot(&id, &owner)
            .map_err(|e| e.to_string())?
            .ok_or("session not found")?;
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
