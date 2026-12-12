//! Shared local execution preparation for the call commands.
use super::UsageError;
use crate::composition::{
    Composition,
    execution::{
        build::{self, LocalExecutionConfig},
        host_overrides::{AgentResume, HostOverrides},
        provider::ResolvedCaller,
        resolve,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls},
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use std::collections::BTreeMap;
use tokio_util::sync::CancellationToken;

type Options = BTreeMap<String, String>;
pub(super) fn insert_option(
    options: &mut Options,
    name: String,
    value: String,
) -> Result<(), UsageError> {
    match name.as_str() {
        "workflow-definition-dir"
        | "variables"
        | "message-json"
        | "message-file"
        | "session-store"
        | "artifact-root"
        | "mock-scenario"
        | "resume-step-exec"
        | "continue-session"
        | "prompt-variant" => {}
        "supervisor-mode" => {
            return Err(UsageError(
                "--supervisor-mode is unavailable until P7-16e-B".into(),
            ));
        }
        "timeout-ms" | "max-steps" if value.parse::<i32>().is_ok_and(|n| n > 0) => {}
        _ => return Err(UsageError(format!("invalid option --{name}"))),
    }
    if options.insert(name.clone(), value).is_some() {
        return Err(UsageError(format!("duplicate --{name}")));
    }
    Ok(())
}
pub(super) fn validate_options(options: &Options) -> Result<(), UsageError> {
    if options.contains_key("message-json") && options.contains_key("message-file") {
        return Err(UsageError(
            "--message-json and --message-file are mutually exclusive".into(),
        ));
    }
    if options.contains_key("mock-scenario")
        && (options.contains_key("resume-step-exec") || options.contains_key("continue-session"))
    {
        return Err(UsageError(
            "agent resume cannot be combined with --mock-scenario".into(),
        ));
    }
    Ok(())
}
fn read_json(source: &str) -> Result<serde_json::Value, String> {
    let s = if let Some(path) = source.strip_prefix('@') {
        std::fs::read_to_string(path).map_err(|e| e.to_string())?
    } else {
        source.to_owned()
    };
    serde_json::from_str(&s).map_err(|e| e.to_string())
}
pub(super) async fn run_step(
    ctx: &Composition,
    workflow: &str,
    step: &str,
    options: &Options,
    cancel: CancellationToken,
) -> Result<(), String> {
    run(ctx, workflow, None, step, options, cancel).await
}
pub(super) async fn run_workflow(
    ctx: &Composition,
    caller: ResolvedCaller,
    target: &str,
    options: &Options,
    cancel: CancellationToken,
) -> Result<(), String> {
    run(ctx, target, Some(caller), "", options, cancel).await
}
async fn run(
    ctx: &Composition,
    workflow: &str,
    caller: Option<ResolvedCaller>,
    step: &str,
    options: &Options,
    cancel: CancellationToken,
) -> Result<(), String> {
    let mut vars = match options.get("variables") {
        Some(v) => read_json(v)?,
        None => serde_json::json!({}),
    };
    let map = vars
        .as_object_mut()
        .ok_or("variables must be a JSON object")?;
    if let Some(message) = options.get("message-json") {
        map.insert("message".into(), read_json(message)?);
    }
    if let Some(path) = options.get("message-file") {
        map.insert("message".into(), read_json(&format!("@{path}"))?);
    }
    let host = HostOverrides {
        prompt_variant: options.get("prompt-variant").cloned(),
        agent_resume: if options.contains_key("resume-step-exec")
            || options.contains_key("continue-session")
        {
            Some(AgentResume {
                target_step: if caller.is_some() {
                    None
                } else {
                    Some(step.to_owned())
                },
                execution: options.get("resume-step-exec").cloned(),
                session: options.get("continue-session").cloned(),
            })
        } else {
            None
        },
        ..Default::default()
    };
    let variables = WorkflowJsonObject::new(vars).ok_or("variables must be an object")?;
    let definition_dir = options
        .get("workflow-definition-dir")
        .map(std::path::Path::new);
    let reference = resolve::classify(workflow, definition_dir, &ctx.cwd);
    let store =
        LocalSessionStore::open(options.get("session-store").map(std::path::Path::new), ctx)
            .map_err(|e| e.to_string())?;
    let (execution, workflow_name, _) = build::build_with_overrides(
        ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: options
                .get("artifact-root")
                .map(|path| ctx.cwd.join(path))
                .unwrap_or_else(|| ctx.app_root.join("artifacts")),
            scenario: options.get("mock-scenario").map(Into::into),
            workflow_ref: reference,
            scope: WorkflowScope::Auto,
        },
        &host,
    )
    .await
    .map_err(|e| match e {
        build::BuildError::Rejected(rejection) if rejection.code == "INVALID_EXECUTION" => {
            format!("INVALID_EXECUTION: {}", rejection.message)
        }
        other => other.to_string(),
    })?;
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name,
        runtime_variables: Some(variables),
        instance_identity: None,
        node_patch: None,
        max_steps: options.get("max-steps").and_then(|s| s.parse().ok()),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    let controls = LaunchControls {
        cancel: Some(cancel.clone()),
        session_started: None,
    };
    let future = async {
        if let Some(caller) = caller {
            execution
                .call_workflow(
                    caller,
                    crate::composition::execution::request::LocalLaunch {
                        input,
                        controls,
                        run: Default::default(),
                        host,
                    },
                )
                .await
        } else {
            execution
                .run_single_step(input, step, None, controls, &host)
                .await
        }
    };
    let result = if let Some(timeout) = options.get("timeout-ms") {
        let millis = timeout.parse().map_err(|_| "invalid timeout")?;
        tokio::pin!(future);
        match tokio::time::timeout(std::time::Duration::from_millis(millis), &mut future).await {
            Ok(result) => result,
            Err(_) => {
                cancel.cancel();
                // Drive cooperative cancellation through session and call-anchor cleanup.
                let _ = future.await;
                return Err("execution timed out".into());
            }
        }
    } else {
        future.await
    }
    .map_err(|e| {
        if e.code == "INVALID_EXECUTION" {
            format!("INVALID_EXECUTION: {}", e.message)
        } else {
            e.message
        }
    })?;
    let id = noko_session::SessionId::new(&result.session_id).map_err(|e| e.to_string())?;
    let snapshot = execution
        .snapshot(&id)
        .map_err(|e| e.to_string())?
        .ok_or("session snapshot unavailable")?;
    let output = snapshot
        .executions
        .iter()
        .rev()
        .find_map(|e| e.accepted_output.clone())
        .unwrap_or(serde_json::Value::Null);
    let mut output = serde_json::json!({"sessionId": result.session_id, "status": result.status, "output": output});
    output.sort_all_objects();
    println!("{output}");
    if result.exit_code != 0 {
        return Err("workflow execution failed".into());
    }
    Ok(())
}
