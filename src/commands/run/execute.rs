use super::RunArgs;
use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::{self, BuildError, LocalExecutionConfig},
            frames,
            provider::{LocalResumeOverrides, LocalRunOverrides},
            resolve::{self, ResolutionError},
        },
        session_store::{LocalSessionStore, SessionStoreError},
    },
};
use noko_graphql::{
    execution::{
        ExecuteWorkflowInput, ExecuteWorkflowOptionsInput, ExecutionRejection, LaunchControls,
        ResumeSessionInput, StallRecoveryInput, StallStrategyInput,
    },
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use noko_session::{FailureKind, SessionId, SessionSnapshot, SessionStatus};
use noko_workflow::model::{StallRecoveryPolicy, StallStrategy};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

pub(super) fn variables(args: &RunArgs) -> Result<Value, String> {
    let mut map = serde_json::Map::new();
    let mut merge = |data: &str| -> Result<(), String> {
        let value: Value = serde_json::from_str(data).map_err(|e| e.to_string())?;
        let object = value.as_object().ok_or("variables must be a JSON object")?;
        map.extend(object.clone());
        Ok(())
    };
    if let Some(source) = &args.variables {
        let content = if let Some(path) = source.strip_prefix('@') {
            std::fs::read_to_string(path).map_err(|e| e.to_string())?
        } else {
            source.clone()
        };
        merge(&content)?;
    }
    if let Some(path) = &args.variables_file {
        merge(&std::fs::read_to_string(path).map_err(|e| e.to_string())?)?;
    }
    for pair in &args.vars {
        let (key, value) = pair.split_once('=').ok_or("--var requires k=v")?;
        map.insert(
            key.into(),
            serde_json::from_str(value).unwrap_or_else(|_| Value::String(value.into())),
        );
    }
    Ok(Value::Object(map))
}
fn checked<T: TryInto<i32>>(value: Option<T>) -> Result<Option<i32>, String> {
    value
        .map(|v| {
            v.try_into()
                .map_err(|_| "numeric option out of range".to_string())
        })
        .transpose()
}
fn stall(p: StallRecoveryPolicy) -> Result<StallRecoveryInput, String> {
    Ok(StallRecoveryInput {
        enabled: p.enabled,
        check_interval_seconds: checked(p.check_interval_seconds)?,
        stall_threshold_seconds: checked(p.stall_threshold_seconds)?,
        nudge_grace_seconds: checked(p.nudge_grace_seconds)?,
        strategy: p.strategy.map(|s| match s {
            StallStrategy::Nudge => StallStrategyInput::Nudge,
            StallStrategy::Rerun => StallStrategyInput::Rerun,
        }),
        nudge_prompt: p.nudge_prompt,
        max_nudges: checked(p.max_nudges)?,
        max_handover_restarts: checked(p.max_handover_restarts)?,
        handover_prompt_template: p.handover_prompt_template,
    })
}
fn error(message: impl std::fmt::Display, status: ExitStatus) -> ExitStatus {
    eprintln!("{message}");
    status
}
fn rejection(e: ExecutionRejection) -> ExitStatus {
    let status = if e.code == "UNSUPPORTED_OVERRIDE" {
        ExitStatus::Usage
    } else {
        ExitStatus::Failure
    };
    error(format!("{}: {}", e.code, e.message), status)
}
fn build_error(e: BuildError) -> ExitStatus {
    match e {
        BuildError::Usage(s) => error(s, ExitStatus::Usage),
        BuildError::Container(e) => error(e, ExitStatus::ContainerGuard),
        BuildError::Rejected(e) => rejection(e),
        BuildError::Resolution(e) => {
            let status = if matches!(
                e,
                ResolutionError::UnknownWorkflow
                    | ResolutionError::Ambiguous
                    | ResolutionError::Catalog(_)
            ) {
                ExitStatus::Failure
            } else {
                ExitStatus::Usage
            };
            error(e, status)
        }
    }
}
fn output(snapshot: &SessionSnapshot) -> Value {
    snapshot
        .executions
        .iter()
        .rev()
        .find_map(|e| e.accepted_output.clone())
        .unwrap_or(Value::Null)
}
fn emit(mode: &str, before: Option<&SessionSnapshot>, snapshot: &SessionSnapshot) {
    for frame in frames::diff(before, snapshot) {
        match mode {
            "jsonl" => println!("{}", serde_json::to_string(&frame).unwrap_or_default()),
            "text" => match frame {
                frames::Frame::AgentSilenceWarning { .. } => {}
                frames::Frame::SessionStarted { .. } => eprintln!("session started"),
                frames::Frame::StepCompleted { execution } => eprintln!(
                    "step {}: {:?}",
                    execution.step_id.as_str(),
                    execution.status
                ),
                frames::Frame::SessionFinished { snapshot } => {
                    eprintln!("session {:?}", snapshot.status)
                }
            },
            _ => {}
        }
    }
}
fn final_status(s: &SessionSnapshot) -> ExitStatus {
    // NoEvidence is reserved for loop commands; FailureKind has no missing-evidence variant.
    match s.status {
        SessionStatus::Completed => ExitStatus::Success,
        SessionStatus::Suspended => ExitStatus::HandoverSuspended,
        SessionStatus::Failed if s.failure_kind == Some(FailureKind::LoopNotConverging) => {
            ExitStatus::LoopGate
        }
        _ => ExitStatus::Failure,
    }
}
pub(super) async fn run(args: RunArgs, ctx: &Composition, cancel: CancellationToken) -> ExitStatus {
    if args.endpoint.is_some() {
        return super::remote::run(&args, ctx, &cancel).await;
    }
    if args.instance.is_some() {
        return rejection(ExecutionRejection {
            code: "UNSUPPORTED_OVERRIDE".into(),
            message: "--instance: named instances are deferred to IMPL-11".into(),
        });
    }
    let overrides = LocalRunOverrides {
        instance_scope: args.instance_scope.clone(),
        save_instance: args.save_instance.clone(),
    };
    if let Err(e) = overrides.validate() {
        return rejection(e);
    }
    let vars = match variables(&args) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let max_concurrency = match checked(args.max_concurrency) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let node_patch = args.node_patch.clone().and_then(WorkflowJsonObject::new);
    let max_steps = match checked(args.max_steps) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let max_loop_iterations = match checked(args.max_loop_iterations) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let default_timeout_ms = match checked(args.default_timeout_ms) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let stall_input = match stall(args.stall.clone()) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let working = args.working_dir.clone().unwrap_or_else(|| ctx.cwd.clone());
    let working = if working.is_absolute() {
        working
    } else {
        ctx.cwd.join(working)
    };
    let scope = args.scope.unwrap_or(WorkflowScope::Auto);
    let reference = if args.from_registry {
        resolve::WorkflowRef::Registered(args.workflow_ref.clone())
    } else {
        resolve::classify(
            &args.workflow_ref,
            args.workflow_definition_dir.as_deref(),
            &working,
        )
    };
    let store = match LocalSessionStore::open(args.session_store.as_deref(), ctx) {
        Ok(s) => s,
        Err(e) => {
            let status = if matches!(e, SessionStoreError::NotADirectory(_)) {
                ExitStatus::Usage
            } else {
                ExitStatus::Failure
            };
            return error(e, status);
        }
    };
    let (execution, workflow_name, workflow_id) = match build::build_with_identity(
        ctx,
        LocalExecutionConfig {
            working_dir: working.clone(),
            store,
            artifact_root: args
                .artifact_root
                .unwrap_or_else(|| ctx.app_root.join("artifacts")),
            scenario: args.mock_scenario.map(Into::into),
            workflow_ref: reference,
            scope,
        },
    )
    .await
    {
        Ok(v) => v,
        Err(e) => return build_error(e),
    };
    let definition = match execution.resolve_definition(&workflow_name) {
        Ok(v) => v,
        Err(e) => return rejection(e),
    };
    if let Err(issues) = noko_workflow::validate::validate_request_stall_override(
        &definition.definition,
        &args.stall,
    ) {
        for issue in issues {
            eprintln!("{}: {}", issue.path, issue.message);
        }
        return ExitStatus::Usage;
    }
    if let Some(id) = &args.resume_session_id {
        let id = match SessionId::new(id) {
            Ok(v) => v,
            Err(e) => return error(e, ExitStatus::Failure),
        };
        match execution.snapshot(&id) {
            Ok(Some(s)) if s.workflow_id == workflow_id => {}
            Ok(_) => {
                return error(
                    "session not found or workflow mismatch",
                    ExitStatus::Failure,
                );
            }
            Err(e) => return error(e, ExitStatus::Failure),
        }
    }
    let (tx, mut rx) = tokio::sync::oneshot::channel();
    let controls = LaunchControls {
        cancel: Some(cancel.clone()),
        session_started: Some(tx),
    };
    let future = async {
        if let Some(ref id) = args.resume_session_id {
            execution
                .resume_with_overrides(
                    ResumeSessionInput {
                        workflow_id: workflow_id.as_str().into(),
                        session_id: id.clone(),
                        manager_session_id: None,
                    },
                    LocalResumeOverrides {
                        max_steps,
                        retry_failed_step: args.retry_failed_step,
                    },
                    controls,
                )
                .await
                .map(|p| p.session_id)
        } else {
            execution
                .launch_with_options(
                    ExecuteWorkflowInput {
                        workflow_name,
                        runtime_variables: WorkflowJsonObject::new(vars),
                        instance_identity: args.instance,
                        node_patch,
                        max_steps,
                        max_concurrency,
                        max_loop_iterations,
                        disable_default_loop_guard: args.disable_default_loop_guard.then_some(true),
                        default_timeout_ms,
                        bot_id: None,
                        stall_recovery: (args.stall != StallRecoveryPolicy::default())
                            .then_some(stall_input),
                    },
                    ExecuteWorkflowOptionsInput {
                        entry_step: args.entry_step.clone(),
                    },
                    controls,
                )
                .await
                .map(|p| Some(p.session_id))
        }
    };
    tokio::pin!(future);
    let mut timer = Box::pin(tokio::time::sleep(Duration::from_millis(
        args.timeout_ms.unwrap_or(u64::MAX),
    )));
    let mut tick = tokio::time::interval(Duration::from_millis(100));
    let mut id = None;
    let mut receiver_open = true;
    let mut previous = None;
    let mut monitor = super::silence::Monitor::new(
        args.agent_silence_warning_ms,
        args.agent_silence_monitor_interval_ms,
    );
    let mut timed_out = false;
    let mode = args.output.as_deref().unwrap_or("text");
    let result = loop {
        tokio::select! {
            result = &mut future => break result,
            received = &mut rx, if receiver_open => { receiver_open = false; if let Ok(value) = received { id = SessionId::new(value).ok(); } },
            _ = &mut timer, if !timed_out => { timed_out = true; cancel.cancel(); },
            _ = tick.tick(), if id.is_some() => { if let Some(snapshot) = id.as_ref().and_then(|id| execution.snapshot(id).ok().flatten()) { emit(mode, previous.as_ref(), &snapshot); monitor.poll(&snapshot, mode); previous = Some(snapshot); } }
        }
    };
    let result_id = match result {
        Ok(v) => v,
        Err(e) => return rejection(e),
    };
    let id = result_id.and_then(|s| SessionId::new(s).ok()).or(id);
    let Some(snapshot) = id
        .as_ref()
        .and_then(|id| execution.snapshot(id).ok().flatten())
    else {
        return error("session snapshot unavailable", ExitStatus::Failure);
    };
    emit(mode, previous.as_ref(), &snapshot);
    if args.retry_failed_step || (args.resume_session_id.is_some() && args.max_steps.is_some()) {
        eprintln!("sessionId: {}", snapshot.session_id);
    }
    let result = output(&snapshot);
    let status = if timed_out {
        "timed_out".to_string()
    } else {
        serde_json::to_value(snapshot.status)
            .ok()
            .and_then(|s| s.as_str().map(str::to_owned))
            .unwrap_or_else(|| "failed".into())
    };
    match mode {
        "json" => println!(
            "{}",
            json!({"sessionId":snapshot.session_id.as_str(), "status":status, "output":result})
        ),
        "text" => match result {
            Value::String(s) => println!("{s}"),
            other => println!(
                "{}",
                serde_json::to_string_pretty(&other).unwrap_or_default()
            ),
        },
        _ => {}
    }
    if timed_out {
        ExitStatus::Failure
    } else {
        final_status(&snapshot)
    }
}
