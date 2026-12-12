#[path = "dotenv.rs"]
mod dotenv;
#[path = "plugin_scan.rs"]
mod plugin_scan;

use super::{RunArgs, host_grants::HostGrants};
use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::{
            build::{self, BuildError, LocalExecutionConfig},
            frames,
            host_overrides::HostOverrides,
            provider::LocalResumeOverrides,
            resolve::{self, ResolutionError},
        },
        instances::effective,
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
use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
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
fn contract_failure(snapshot: &SessionSnapshot) -> Option<&'static str> {
    let reason = snapshot
        .executions
        .iter()
        .rev()
        .find_map(|execution| execution.failure_reason.as_deref())?;
    ["permission-refused", "insufficient-credits", "refusal"]
        .into_iter()
        .find(|class| {
            reason == *class
                || reason
                    .strip_suffix(*class)
                    .is_some_and(|prefix| prefix.ends_with(": "))
        })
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
fn sort_execution_values(execution: &mut noko_session::StepExecution) {
    execution.input_snapshot.sort_all_objects();
    if let Some(output) = &mut execution.accepted_output {
        output.sort_all_objects();
    }
    execution.metadata.sort_all_objects();
}

fn frame_json(mut frame: frames::Frame) -> String {
    match &mut frame {
        frames::Frame::SessionStarted { snapshot }
        | frames::Frame::SessionFinished { snapshot } => {
            for execution in &mut snapshot.executions {
                sort_execution_values(execution);
            }
            for message in &mut snapshot.messages {
                message.payload.sort_all_objects();
            }
            snapshot.variables.sort_all_objects();
            snapshot.metadata.sort_all_objects();
        }
        frames::Frame::StepCompleted { execution } => sort_execution_values(execution),
        frames::Frame::AgentSilenceWarning { .. } | frames::Frame::Loop(_) => {}
    }
    serde_json::to_string(&frame).unwrap_or_default()
}

fn emit(mode: &str, before: Option<&SessionSnapshot>, snapshot: &SessionSnapshot) {
    for frame in frames::diff(before, snapshot) {
        match mode {
            "jsonl" => println!("{}", frame_json(frame)),
            "text" => match frame {
                frames::Frame::AgentSilenceWarning { .. } => {}
                frames::Frame::Loop(noko_session::RunEvent::LoopStall(event)) => eprintln!(
                    "loop stall at gate {}: {}",
                    event.loop_stall_gate_id, event.loop_stall_violation_kind
                ),
                frames::Frame::Loop(noko_session::RunEvent::BudgetExceeded(event)) => {
                    eprintln!("{}", event.loop_budget_diagnostic)
                }
                frames::Frame::Loop(_) => {}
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
    let vars = match variables(&args) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let max_concurrency = match checked(args.max_concurrency) {
        Ok(v) => v,
        Err(e) => return error(e, ExitStatus::Usage),
    };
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
    let reference = match reference {
        resolve::WorkflowRef::Path(path) => resolve::WorkflowRef::Path(working.join(path)),
        resolve::WorkflowRef::DefinitionDir(path) => {
            resolve::WorkflowRef::DefinitionDir(working.join(path))
        }
        other => other,
    };
    let reference_for_lookup = match &reference {
        resolve::WorkflowRef::Path(path) => resolve::WorkflowRef::Path(path.clone()),
        resolve::WorkflowRef::DefinitionDir(path) => {
            resolve::WorkflowRef::DefinitionDir(path.clone())
        }
        resolve::WorkflowRef::Registered(name) => resolve::WorkflowRef::Registered(name.clone()),
    };
    let mut resolved = match resolve::resolve(reference_for_lookup, &working, &ctx.app_root, scope)
    {
        Ok(value) => value,
        Err(e) => return build_error(BuildError::Resolution(e)),
    };
    let workflow_id = resolved.id.clone();
    let base = match args.instance.as_deref() {
        Some(identity) => match effective::resolve_base_instance(
            &ctx.home,
            &ctx.cwd,
            identity,
            workflow_id.as_str(),
            args.instance_scope.as_deref(),
        ) {
            Ok(base) => base,
            Err(e) => return error(e, ExitStatus::Failure),
        },
        None => None,
    };
    let mut cli = noko_workflow::instance::configuration::Configuration {
        working_directory: args
            .working_dir
            .as_ref()
            .map(|path| path.to_string_lossy().into_owned()),
        default_variables: vars.as_object().cloned().unwrap_or_default(),
        ..Default::default()
    };
    if let Some(patch) = &args.node_patch {
        cli.node_patches = match serde_json::from_value(patch.clone()) {
            Ok(patches) => patches,
            Err(e) => return error(e, ExitStatus::Usage),
        };
    }
    let effective = effective::merge(base.as_ref().map(|(definition, _)| definition), &cli);
    let instance_dir = base
        .as_ref()
        .and_then(|(_, path)| path.parent())
        .unwrap_or(&ctx.cwd);
    let working = if args.working_dir.is_some() {
        working
    } else if let Some(path) = &effective.working_directory {
        match std::fs::canonicalize(instance_dir.join(path)) {
            Ok(path) => path,
            Err(e) => {
                return error(
                    format!("cannot resolve instance working directory: {e}"),
                    ExitStatus::Failure,
                );
            }
        }
    } else {
        working
    };
    if let resolve::WorkflowRef::Registered(name) = &reference {
        let effective_resolved = match resolve::resolve(
            resolve::WorkflowRef::Registered(name.clone()),
            &working,
            &ctx.app_root,
            scope,
        ) {
            Ok(value) => value,
            Err(e) => return build_error(BuildError::Resolution(e)),
        };
        if effective_resolved.id != workflow_id {
            return error(
                "INSTANCE_WORKFLOW_MISMATCH: effective working directory resolves a different workflow",
                ExitStatus::Failure,
            );
        }
        resolved = effective_resolved;
    }
    let env = match dotenv::load(instance_dir, &effective) {
        Ok(env) => env,
        Err(e) => return error(e, ExitStatus::Failure),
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
    let artifact_root = args
        .artifact_root
        .clone()
        .unwrap_or_else(|| ctx.app_root.join("artifacts"));
    let media_artifacts = if let Some(session) = &args.resume_session_id {
        let id = match SessionId::new(session) {
            Ok(id) => id,
            Err(e) => return error(e, ExitStatus::Usage),
        };
        let loaded = match store.store.load_owned_snapshot_with_admission(
            &id,
            &crate::composition::session_store::local_session_owner_id(),
        ) {
            Ok(Some(value)) => value,
            Ok(None) => {
                return error(
                    "session not found or workflow mismatch",
                    ExitStatus::Failure,
                );
            }
            Err(e) => return error(e, ExitStatus::Failure),
        };
        super::attachments::recover(
            loaded
                .admission
                .as_ref()
                .and_then(|value| value.get("artifactBinding")),
        )
    } else {
        super::attachments::stage(&args.attachments, &working, &artifact_root)
    };
    let media_artifacts = match media_artifacts {
        Ok(value) => value,
        Err(e) => return error(e, ExitStatus::Usage),
    };
    let (_, bundle) = match resolved.catalog.load_resolved(&WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: resolved.name.clone(),
        origin_id: Some(resolved.origin.clone()),
        include_deactivated: false,
    }) {
        Ok(bundle) => bundle,
        Err(e) => return build_error(BuildError::Resolution(ResolutionError::Catalog(e))),
    };
    let has_plugins =
        match plugin_scan::has_plugins((bundle.workflow, bundle.node_payloads), |id| {
            resolved
                .catalog
                .load_callee(id)
                .map(|(_, bundle)| (bundle.workflow, bundle.node_payloads))
                .map_err(|e| e.to_string())
        }) {
            Ok(value) => value,
            Err(e) => return error(e, ExitStatus::Failure),
        };
    let plugin_listener = if has_plugins {
        match crate::composition::serve::standalone::PluginListener::start(
            ctx,
            &working,
            args.session_store.as_deref(),
        )
        .await
        {
            Ok(listener) => Some(listener),
            Err(e) => return error(e, ExitStatus::Failure),
        }
    } else {
        None
    };
    // Reported with the run so the authority it held is visible afterwards.
    let host_grants = args
        .allow_git_commit
        .then(|| HostGrants::prepare(args.allow_git_push, &working, &artifact_root))
        .transpose();
    let mut host_grants = match host_grants {
        Ok(value) => value,
        Err(e) => return grants_error(e),
    };
    let overrides = HostOverrides {
        git: crate::composition::execution::git_grant::GitOptIn::operator(
            args.allow_git_commit,
            args.allow_git_push,
        ),
        env,
        media_artifact_workflow: (!media_artifacts.is_empty())
            .then(|| (resolved.origin.clone(), workflow_id.clone())),
        media_artifacts,
        serve_plugins: Some(
            crate::composition::execution::host_overrides::ServePlugins {
                registry: plugin_listener.as_ref().map_or_else(
                    noko_plugin::invocation::PluginInvocationRegistry::new,
                    |listener| listener.registry.clone(),
                ),
                api_url: plugin_listener
                    .as_ref()
                    .map(|listener| listener.api_url.clone()),
            },
        ),
        ..Default::default()
    };
    let (execution, workflow_name, workflow_id) = match build::build_with_overrides(
        ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: working,
            store,
            artifact_root,
            scenario: args.mock_scenario.map(Into::into),
            workflow_ref: reference,
            scope,
        },
        &overrides,
    )
    .await
    {
        Ok(value) => value,
        Err(e) => return build_error(e),
    };
    let node_patch = if effective.node_patches.is_empty() {
        None
    } else {
        match serde_json::to_value(&effective.node_patches) {
            Ok(value) => WorkflowJsonObject::new(value),
            Err(e) => return error(e, ExitStatus::Failure),
        }
    };
    let definition = match execution.resolve_definition(&workflow_name) {
        Ok(v) => v,
        Err(e) => return rejection(e),
    };
    if let Err(e) = noko_workflow::model::validate_direct_run_pool(
        definition
            .definition
            .authored()
            .defaults
            .autonomous_pool
            .as_ref(),
    ) {
        return error(e, ExitStatus::Usage);
    }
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
    let mode = args.output.as_deref().unwrap_or("text");
    // A resumed session is known now and may not announce its admission.
    if let (Some(grants), Some(id)) = (&mut host_grants, &args.resume_session_id) {
        let id = match SessionId::new(id) {
            Ok(v) => v,
            Err(e) => return error(e, ExitStatus::Failure),
        };
        if let Err(e) = grants.record(&id, mode) {
            return grants_error(e);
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
                        acknowledge_interrupted: args.acknowledge_interrupted.clone(),
                    },
                    controls,
                )
                .await
                .map(|p| p.session_id)
        } else {
            execution
                .launch_with_options(
                    ExecuteWorkflowInput {
                        topic: None,
                        workflow_name,
                        runtime_variables: WorkflowJsonObject::new(Value::Object(
                            effective.default_variables.clone(),
                        )),
                        instance_identity: None,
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
    let mut save_result = None;
    let mut saved_effective = effective.clone();
    for (path, base_dir) in [
        (
            &mut saved_effective.working_directory,
            if args.working_dir.is_some() {
                &ctx.cwd
            } else {
                instance_dir
            },
        ),
        (&mut saved_effective.environment_file_path, instance_dir),
    ] {
        if let Some(value) = path
            && std::path::Path::new(value).is_relative()
        {
            *value = base_dir.join(&*value).to_string_lossy().into_owned();
        }
    }
    let save_after_admission = || {
        args.save_instance.as_ref().map(|identity| {
            effective::save_effective(
                &ctx.home,
                &ctx.cwd,
                identity,
                args.instance_scope.as_deref().unwrap_or("project"),
                workflow_id.as_str(),
                &saved_effective,
            )
        })
    };
    let mut previous = None;
    let mut monitor = super::silence::Monitor::new(
        args.agent_silence_warning_ms,
        args.agent_silence_monitor_interval_ms,
    );
    let mut timed_out = false;
    let mut grants_failure = None;
    let result = loop {
        tokio::select! {
            result = &mut future => break result,
            received = &mut rx, if receiver_open => {
                receiver_open = false;
                if let Ok(value) = received {
                    id = SessionId::new(value).ok();
                    if let (Some(grants), Some(id)) = (&mut host_grants, &id) {
                        grants_failure = grants.record(id, mode).err();
                    }
                    save_result = save_after_admission();
                    if grants_failure.is_some() || matches!(save_result, Some(Err(_))) {
                        cancel.cancel();
                    }
                }
            },
            _ = &mut timer, if !timed_out => { timed_out = true; cancel.cancel(); },
            _ = tick.tick(), if id.is_some() => { if let Some(snapshot) = id.as_ref().and_then(|id| execution.snapshot(id).ok().flatten()) { emit(mode, previous.as_ref(), &snapshot); monitor.poll(&snapshot, mode); previous = Some(snapshot); } }
        }
    };
    // A fast execution can finish before select observes the admission notification.
    if receiver_open && let Ok(value) = rx.try_recv() {
        id = SessionId::new(value).ok();
        save_result = save_after_admission();
    }
    // Recorded before any outcome is examined: a failed run can still have
    // committed.
    if let (Some(grants), Some(id)) = (&mut host_grants, &id) {
        grants_failure = grants_failure.or(grants.record(id, mode).err());
    }
    if let Some(e) = grants_failure {
        return grants_error(e);
    }
    if let Some(Err(e)) = save_result {
        return error(e, ExitStatus::Failure);
    }
    let result_id = match result {
        Ok(v) => v,
        Err(e) => {
            if id.is_none() {
                id = rx
                    .try_recv()
                    .ok()
                    .and_then(|value| SessionId::new(value).ok());
            }
            if mode == "json"
                && let Some(class) = id
                    .as_ref()
                    .and_then(|id| execution.snapshot(id).ok().flatten())
                    .as_ref()
                    .and_then(contract_failure)
            {
                let class = if class == "permission-refused" {
                    "permission_refused"
                } else {
                    class
                };
                eprintln!("{}", json!({"error_class":class}));
                return ExitStatus::Failure;
            }
            return rejection(e);
        }
    };
    let id = result_id.and_then(|s| SessionId::new(s).ok()).or(id);
    let Some(snapshot) = id
        .as_ref()
        .and_then(|id| execution.snapshot(id).ok().flatten())
    else {
        return error("session snapshot unavailable", ExitStatus::Failure);
    };
    emit(mode, previous.as_ref(), &snapshot);
    // No-op unless the session id was only learned from the result.
    if let Some(grants) = &mut host_grants
        && let Err(e) = grants.record(&snapshot.session_id, mode)
    {
        return grants_error(e);
    }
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
        "json" => {
            let mut envelope = json!({"sessionId":snapshot.session_id.as_str(), "session":{"sessionId":snapshot.session_id.as_str()}, "status":status, "rootOutput":result, "output":result});
            if let Some(grants) = &host_grants {
                envelope["hostGrants"] = grants.value().clone();
            }
            envelope.sort_all_objects();
            println!("{envelope}");
        }
        "text" => match result {
            Value::String(s) => println!("{s}"),
            mut other => {
                other.sort_all_objects();
                println!(
                    "{}",
                    serde_json::to_string_pretty(&other).unwrap_or_default()
                );
            }
        },
        _ => {}
    }
    if timed_out {
        ExitStatus::Failure
    } else {
        final_status(&snapshot)
    }
}

fn grants_error(e: std::io::Error) -> ExitStatus {
    error(
        format!("cannot record host grants: {e}"),
        ExitStatus::Failure,
    )
}

#[cfg(test)]
mod frame_json_tests {
    use super::*;

    #[test]
    fn frame_json_sorts_embedded_values_and_keeps_typed_order() {
        let snapshot: SessionSnapshot = serde_json::from_str(r#"{
            "sessionId":"s", "rootSessionId":"s", "parentSessionId":null,
            "workflowId":"w", "status":"completed", "failureKind":null,
            "currentStepId":null, "createdAt":"2026-01-01T00:00:00Z", "updatedAt":"2026-01-01T00:00:00Z",
            "executions":[{"executionId":"e", "stepId":"a", "nodeId":"a", "attempt":1,
              "status":"completed", "failureKind":null, "failureReason":null,
              "inputSnapshot":{"z":1,"a":{"z":1,"a":2}}, "acceptedOutput":{"z":1,"a":2},
              "outputDigest":null, "startedAt":"2026-01-01T00:00:00Z", "completedAt":null,
              "tokens":0, "cost":0, "durationMs":0, "backend":null, "metadata":{"z":1,"a":2}}],
            "messages":[], "variables":{"z":1,"a":2}, "recoveryLineage":null, "metadata":{"z":1,"a":2}
        }"#).unwrap();
        let execution = frame_json(frames::Frame::StepCompleted {
            execution: snapshot.executions[0].clone(),
        });
        assert!(
            execution.starts_with(
                r#"{"type":"step.completed","execution":{"executionId":"e","stepId":"a"#
            )
        );
        assert!(execution.contains(r#""inputSnapshot":{"a":{"a":2,"z":1},"z":1}"#));
        assert!(execution.contains(r#""acceptedOutput":{"a":2,"z":1}"#));
        assert!(execution.contains(r#""metadata":{"a":2,"z":1}"#));
        let session = frame_json(frames::Frame::SessionFinished { snapshot });
        assert!(session.starts_with(
            r#"{"type":"session.finished","snapshot":{"sessionId":"s","rootSessionId":"s"#
        ));
        assert!(session.contains(r#""variables":{"a":2,"z":1}"#));
    }
}
