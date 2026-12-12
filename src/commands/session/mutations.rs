//! Session mutations backed by the owner-bound execution provider.
use super::Command;
use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::{self, LocalExecutionConfig},
            resolve,
        },
        session_store::LocalSessionStore,
    },
};
use noko_registry::catalog::WorkflowScope;
use noko_session::SessionId;
use noko_store_sqlite::workflows::PackageScope;
use std::path::PathBuf;

pub(super) async fn run(command: &Command, ctx: &Composition) -> Result<ExitStatus, String> {
    let expected = if command.action == "rerun" { 2 } else { 1 };
    if command.positional.len() != expected {
        return Err(format!("expected {expected} positional arguments"));
    }
    if command.action == "continue"
        && [
            "prompt-variant",
            "continue-session",
            "resume-step-exec",
            "follow",
        ]
        .iter()
        .any(|option| command.options.contains_key(*option))
    {
        eprintln!(
            "UNSUPPORTED_OVERRIDE: continue payload overrides are not supported by the execution provider"
        );
        return Ok(ExitStatus::Usage);
    }
    let id = SessionId::new(command.positional[0].clone()).map_err(|e| e.to_string())?;
    let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    let owner = crate::composition::session_store::local_session_owner_id();
    let (workflow, snapshot) = store
        .store
        .try_load_owned_snapshot(&id, &owner)
        .map_err(|e| e.to_string())?
        .ok_or("session not found")?;
    // An input-free continue of a finished session needs no workflow source.
    // Input is passed to the provider, which refuses it with a diagnostic.
    if command.action == "continue"
        && command.value("message-json").is_none()
        && command.value("message-file").is_none()
        && let Some(reply) = super::terminal::answer(&snapshot)
    {
        // Retired messages are reported the same way resume reports them.
        super::resume::check_not_retired(&store, &id)?;
        return Ok(super::terminal::print(&reply, true));
    }
    let (scope, db_scope) = match command.value("scope") {
        None => (WorkflowScope::Auto, None),
        Some("project") => (WorkflowScope::Project, Some(PackageScope::Project)),
        Some("user") => (WorkflowScope::User, Some(PackageScope::User)),
        Some(_) => return Err("invalid scope".into()),
    };
    let runtime_cfg = ctx.runtime_config().map_err(|e| e.to_string())?;
    let db_snapshot = resolve::resolve_db_workflow(ctx, &store, &workflow, db_scope, false)
        .map_err(|e| e.to_string())?;
    let reference = resolve::WorkflowRef::Registered(db_snapshot.record.id);
    let execution = build::build(
        ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: runtime_cfg.paths.artifact_root.clone(),
            scenario: command.value("mock-scenario").map(PathBuf::from),
            workflow_ref: reference,
            scope,
        },
    )
    .await
    .map_err(|e| e.to_string())?;
    if command.action == "rerun" {
        let result = execution
            .rerun_with_options(
                noko_graphql::execution::RerunSessionInput {
                    workflow_id: snapshot.workflow_id.to_string(),
                    session_id: id.to_string(),
                    step_id: command.positional[1].clone(),
                    manager_session_id: None,
                },
                noko_graphql::execution::RerunSessionOptionsInput {
                    preserve_history: command
                        .options
                        .contains_key("preserve-history")
                        .then_some(true),
                    max_steps: command
                        .value("max-steps")
                        .map(str::parse)
                        .transpose()
                        .map_err(|_| "invalid --max-steps")?,
                },
            )
            .await
            .map_err(|e| format!("{}: {}", e.code, e.message))?;
        let mut output = serde_json::json!({"accepted": result.result.accepted, "status": result.result.status, "sessionId": result.session_id, "diagnostics": result.result.diagnostics});
        output.sort_all_objects();
        println!("{output}");
        Ok(if result.result.accepted {
            ExitStatus::Success
        } else {
            ExitStatus::Failure
        })
    } else {
        let message = match (command.value("message-json"), command.value("message-file")) {
            (Some(_), Some(_)) => {
                return Err("--message-json and --message-file are mutually exclusive".into());
            }
            (Some(json), None) => json.to_owned(),
            (None, Some(path)) => std::fs::read_to_string(path)
                .map_err(|e| format!("cannot read message file: {e}"))?,
            (None, None) => "{}".to_owned(),
        };
        let value =
            serde_json::from_str(&message).map_err(|e| format!("invalid message JSON: {e}"))?;
        let input = noko_graphql::registry::WorkflowJsonObject::new(value)
            .ok_or("message must be a JSON object")?;
        let result = execution
            .continue_session(noko_graphql::execution::ContinueSessionInput {
                workflow_id: snapshot.workflow_id.to_string(),
                session_id: id.to_string(),
                input,
            })
            .await;
        let result = match result {
            Ok(result) => result,
            Err(e) => {
                eprintln!("{}: {}", e.code, e.message);
                return Ok(
                    if matches!(
                        e.code.as_str(),
                        "CONTINUATION_UNSUPPORTED" | "UNSUPPORTED_OVERRIDE"
                    ) {
                        ExitStatus::Usage
                    } else {
                        ExitStatus::Failure
                    },
                );
            }
        };
        let mut output = serde_json::json!({"accepted": result.accepted, "status": result.status, "diagnostics": result.diagnostics});
        output.sort_all_objects();
        println!("{output}");
        Ok(if result.accepted {
            ExitStatus::Success
        } else {
            ExitStatus::Failure
        })
    }
}
