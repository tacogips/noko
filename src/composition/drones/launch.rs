//! Fail-closed local drone execution using the retained local runner.
use crate::composition::{
    Composition,
    execution::{
        build::{self, LocalExecutionConfig},
        resolve::WorkflowRef,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls},
    registry::WorkflowJsonObject,
};
use noko_orchestrator::{
    caps::{ResolvedLaunchPlan, WorkspaceSnapshot},
    ids::{AttemptId, DroneId, EscalationRequestId},
    launcher::{
        BoxFuture, DroneEventSink, DroneLauncher, DroneSignal, LaunchError, LaunchOutcome,
        OutputPayload,
    },
    output_ref::{AllowedTopics, OutputStore},
    receipt::DroneTerminalStatus,
    state::{DroneEvent, EscalationAnswer, EscalationKind, WatchdogBudget},
};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::Mutex,
};
use tokio_util::sync::CancellationToken;

/// Project a drone ceiling into the sandbox representation. The caller must
/// resolve the common Git directory from trusted repository metadata, rather
/// than assuming that a worktree's `.git` entry is a directory.
fn sandbox_policy(
    ceiling: &noko_tasks::TopicSandboxCeiling,
    working_dir: &Path,
    git_common_dir: &Path,
    checkout: &Path,
    mutating: bool,
) -> Result<(noko_sandbox::SandboxPolicy, bool), LaunchError> {
    if ceiling.allowed_executables.is_some() || !ceiling.denied_executables.is_empty() {
        return Err(LaunchError(
            "sandbox cannot enforce executable restrictions".into(),
        ));
    }
    if mutating && ceiling.max_tier == Some(noko_tasks::PluginTier::Read) {
        return Err(LaunchError(
            "mutating launch exceeds the plugin tier ceiling".into(),
        ));
    }
    let deny_write_paths = ["config", "config.worktree", "hooks", "info"]
        .into_iter()
        .map(|name| git_common_dir.join(name))
        .chain((!checkout.join(".git").is_file()).then(|| checkout.join(".git/config")))
        .collect();
    Ok((
        noko_sandbox::SandboxPolicy {
            backend: noko_sandbox::SandboxBackend::Auto,
            ipc: noko_sandbox::SandboxIpcProfile::GeneralCommand,
            network: noko_sandbox::NetworkPolicy::Denied,
            working_dir: working_dir.to_path_buf(),
            read_paths: Vec::new(),
            write_paths: if mutating {
                vec![working_dir.to_path_buf(), git_common_dir.to_path_buf()]
            } else {
                Vec::new()
            },
            deny_write_paths,
            credential_paths: Vec::new(),
            environment: Default::default(),
        },
        !mutating,
    ))
}

/// Resolve the repository metadata on the host, without inheriting Git overrides.
fn git_common_dir(topic_root: &Path, executable: &Path) -> Result<PathBuf, LaunchError> {
    let root = topic_root
        .canonicalize()
        .map_err(|_| LaunchError("invalid topic root".into()))?;
    let output = std::process::Command::new(executable)
        .env_clear()
        .arg("-C")
        .arg(&root)
        .args(["rev-parse", "--git-common-dir"])
        .output()
        .map_err(|_| LaunchError("cannot resolve Git common directory".into()))?;
    if !output.status.success() {
        return Err(LaunchError("cannot resolve Git common directory".into()));
    }
    let text = std::str::from_utf8(&output.stdout)
        .map_err(|_| LaunchError("invalid Git common directory".into()))?;
    let path = text.strip_suffix('\n').unwrap_or(text);
    if path.is_empty() || path.contains('\n') || path.contains('\0') {
        return Err(LaunchError("invalid Git common directory".into()));
    }
    let common = root
        .join(path)
        .canonicalize()
        .map_err(|_| LaunchError("invalid Git common directory".into()))?;
    if !common.is_dir() {
        return Err(LaunchError("invalid Git common directory".into()));
    }
    Ok(common)
}

/// Ensure the Git paths protected by the sandbox exist before policy compilation.
fn prepare_git_deny_targets(common: &Path) -> Result<(), LaunchError> {
    for name in ["hooks", "info"] {
        std::fs::create_dir_all(common.join(name))
            .map_err(|e| LaunchError(format!("cannot prepare Git deny target {name}: {e}")))?;
    }
    let config = common.join("config.worktree");
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(config)
    {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(LaunchError(format!(
            "cannot prepare Git worktree config: {e}"
        ))),
    }
}

/// Local execution adapter applying the drone sandbox ceiling to live agents.
pub struct LocalDroneLauncher {
    #[cfg(test)]
    agent_test_executor: Option<std::sync::Arc<dyn noko_ai_agents::executor::Executor>>,
    context: Composition,
    acp_session_token_limit: Option<u64>,
    handoff_registry:
        Option<std::sync::Arc<crate::composition::serve::control::acp_registry::AcpRegistry>>,
    budgeted_launch_started: std::sync::atomic::AtomicBool,
    topic_root: PathBuf,
    scenario: Option<PathBuf>,
    outputs: Option<Mutex<OutputStore>>,
    interactions: Mutex<HashMap<(DroneId, AttemptId), noko_runner::library_events::LibraryEvents>>,
}
impl LocalDroneLauncher {
    /// Construct an adapter with captured host context and optional mock scenario.
    pub fn new(
        context: Composition,
        topic_root: PathBuf,
        scenario: Option<PathBuf>,
        outputs: Option<OutputStore>,
    ) -> Self {
        Self {
            #[cfg(test)]
            agent_test_executor: None,
            context,
            acp_session_token_limit: None,
            handoff_registry: None,
            budgeted_launch_started: std::sync::atomic::AtomicBool::new(false),
            topic_root,
            scenario,
            outputs: outputs.map(Mutex::new),
            interactions: Mutex::new(HashMap::new()),
        }
    }
    pub(crate) fn with_handoff_registry(
        mut self,
        registry: Option<
            std::sync::Arc<crate::composition::serve::control::acp_registry::AcpRegistry>,
        >,
    ) -> Self {
        self.handoff_registry = registry;
        self
    }
    /// Create a launcher confined to one metered ACP session.
    pub fn new_with_token_limit(
        context: Composition,
        topic_root: PathBuf,
        outputs: Option<OutputStore>,
        token_limit: u64,
    ) -> Result<Self, LaunchError> {
        if token_limit == 0 {
            return Err(LaunchError("token limit must be positive".into()));
        }
        let mut launcher = Self::new(context, topic_root, None, outputs);
        launcher.acp_session_token_limit = Some(token_limit);
        Ok(launcher)
    }
    fn prepare(&self, plan: &ResolvedLaunchPlan) -> Result<(PathBuf, PathBuf), LaunchError> {
        if let Some(scenario) = &self.scenario
            && !scenario.is_file()
        {
            return Err(LaunchError("mock scenario file not found".into()));
        }
        if plan.caps.is_mutating() && !matches!(&plan.workspace, WorkspaceSnapshot::Worktree { .. })
        {
            return Err(LaunchError("mutating drone requires a worktree".into()));
        }
        let nodes = plan
            .definition
            .get("nodes")
            .and_then(|v| v.as_array())
            .ok_or_else(|| LaunchError("mock workflow has no nodes".into()))?;
        if nodes.is_empty()
            || nodes.iter().any(|n| {
                n.get("kind").and_then(|v| v.as_str()) != Some("agent")
                    || n.get("nodeFile").is_some()
            })
            || plan
                .definition
                .get("nodeRegistry")
                .and_then(|v| v.as_array())
                .is_some_and(|a| !a.is_empty())
            || plan
                .definition
                .get("transitions")
                .and_then(|v| v.as_array())
                .is_some_and(|a| {
                    a.iter().any(|t| {
                        t.pointer("/target/kind").and_then(|v| v.as_str()) != Some("local")
                    })
                })
        {
            return Err(LaunchError(
                "mock workflow contains unsupported execution routes".into(),
            ));
        }
        let root = self
            .context
            .app_root
            .join("drones")
            .join(plan.drone_id.to_string())
            .join("attempts")
            .join(plan.attempt.to_string());
        let workflow = root.join("workflow");
        noko_fsafe::ensure_private_dir(&workflow, &Default::default())
            .map_err(|e| LaunchError(e.to_string()))?;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(workflow.join("workflow.json"))
            .map_err(|e| LaunchError(e.to_string()))?;
        let definition = super::materialize_bound_agents(
            &workflow,
            &plan.definition,
            &plan.payloads,
            Some(&plan.params),
        )
        .map_err(LaunchError)?;
        let bytes =
            super::sorted_json_bytes(&definition).map_err(|e| LaunchError(e.to_string()))?;
        std::io::Write::write_all(&mut file, &bytes).map_err(|e| LaunchError(e.to_string()))?;
        if !plan.previous_outputs.is_empty() {
            let outputs = self
                .outputs
                .as_ref()
                .ok_or_else(|| LaunchError("output store unavailable".into()))?
                .lock()
                .map_err(|_| LaunchError("output store unavailable".into()))?;
            let dir = root.join("inputs/previous");
            noko_fsafe::ensure_private_dir(&dir, &Default::default())
                .map_err(|e| LaunchError(e.to_string()))?;
            for id in &plan.previous_outputs {
                let metadata = outputs
                    .resolve_authorized(&AllowedTopics::Only(vec![plan.topic.clone()]), *id)
                    .map_err(|e| LaunchError(e.to_string()))?
                    .ok_or_else(|| LaunchError("previous output unavailable".into()))?;
                let ext = match metadata.media_type.as_str() {
                    "application/json" => "json",
                    "text/plain" => "txt",
                    _ => "bin",
                };
                let len = usize::try_from(metadata.byte_len)
                    .map_err(|_| LaunchError("previous output too large".into()))?;
                let bytes = outputs
                    .read_range(*id, 0, len)
                    .map_err(|e| LaunchError(e.to_string()))?;
                use std::io::Write;
                use std::os::unix::fs::OpenOptionsExt;
                let mut output = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o400)
                    .open(dir.join(format!("{}.{ext}", metadata.drone)))
                    .map_err(|e| LaunchError(e.to_string()))?;
                output
                    .write_all(&bytes)
                    .map_err(|e| LaunchError(e.to_string()))?;
            }
        }
        let working = match &plan.workspace {
            WorkspaceSnapshot::Worktree { path, .. } if plan.caps.is_mutating() => path.clone(),
            _ => self.topic_root.clone(),
        };
        Ok((root, working))
    }
}
impl DroneLauncher for LocalDroneLauncher {
    fn launch<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        sink: DroneEventSink,
        cancellation: CancellationToken,
    ) -> BoxFuture<'a, Result<LaunchOutcome, LaunchError>> {
        Box::pin(async move {
            if self.acp_session_token_limit.is_some()
                && self
                    .budgeted_launch_started
                    .swap(true, std::sync::atomic::Ordering::AcqRel)
            {
                return Err(LaunchError("budgeted launcher already used".into()));
            }
            let (root, working_dir) = self.prepare(plan)?;
            // Mock executions do not launch a child and need not be in a Git repository.
            // Live executions must resolve linked-worktree metadata on the host.
            let common_dir = if self.scenario.is_some() {
                self.topic_root.join(".git")
            } else {
                let executable = crate::composition::bots::git_executable_for_ctx(&self.context)
                    .ok_or_else(|| LaunchError("Git executable unavailable in PATH".into()))?;
                let common = git_common_dir(&self.topic_root, &executable)?;
                prepare_git_deny_targets(&common)?;
                common
            };
            let (policy, _) = sandbox_policy(
                &plan.effective_policy,
                &working_dir,
                &common_dir,
                &self.topic_root,
                plan.caps.is_mutating(),
            )?;
            let store =
                LocalSessionStore::open_db_file(&root.join("sessions/runtime-message-log.sqlite"))
                    .map_err(|e| LaunchError(e.to_string()))?;
            let workflow_id = crate::composition::execution::resolve::seed_bundle_into_db(
                &store,
                &root.join("workflow"),
            )
            .map_err(LaunchError)?;
            let bridge = noko_runner::library_events::LibraryEvents::new(
                noko_session::SessionId::new(format!("drone-{}", plan.drone_id))
                    .map_err(|e| LaunchError(e.to_string()))?,
                1024,
            );
            let overrides = crate::composition::execution::host_overrides::HostOverrides {
                tool_kind_grants: super::tool_grant::for_plan(plan, &policy),
                #[cfg(test)]
                agent_test_executor: self.agent_test_executor.clone(),
                library_events: Some(bridge.clone()),
                acp_session_token_limit: self.acp_session_token_limit,
                handoff_registrar: self.handoff_registry.as_ref().and_then(|registry| {
                    if !plan.static_valid || !plan.policy_satisfied {
                        return None;
                    }
                    let caps = noko_tui::delegator::SandboxCaps {
                        workspace_write: plan.caps.is_mutating(),
                        network: false,
                        mutating_plugins: plan.caps.mutating_plugin,
                    };
                    Some(std::sync::Arc::new(
                        crate::composition::serve::control::acp_registry::ExecutorRegistrar {
                            registry: registry.clone(),
                            host: caps,
                            topic: caps,
                            requested: caps,
                        },
                    )
                        as std::sync::Arc<
                            dyn noko_ai_agents::driver::acp_external::handoff::HandoffRegistrar,
                        >)
                }),
                ..Default::default()
            };
            let (execution, name, _) = build::build_with_sandbox_policy(
                &self.context,
                LocalExecutionConfig {
                    sandbox_policy: None,
                    working_dir,
                    store,
                    artifact_root: root.join("artifacts"),
                    scenario: self.scenario.clone(),
                    workflow_ref: WorkflowRef::Registered(workflow_id),
                    scope: noko_registry::catalog::WorkflowScope::Auto,
                },
                policy,
                &overrides,
            )
            .await
            .map_err(|e| LaunchError(e.to_string()))?;
            let mut event_rx = bridge.subscribe();
            let key = (plan.drone_id, plan.attempt);
            {
                let mut active = self
                    .interactions
                    .lock()
                    .map_err(|_| LaunchError("interaction registry unavailable".into()))?;
                if active.contains_key(&key) {
                    return Err(LaunchError("attempt already active".into()));
                }
                active.insert(key, bridge);
            }
            let _registration = ActiveRegistration {
                registry: &self.interactions,
                key,
            };
            let variables = WorkflowJsonObject::new(plan.params.clone())
                .ok_or_else(|| LaunchError("params must be an object".into()))?;
            let (tx, mut rx) = tokio::sync::oneshot::channel();
            let input = ExecuteWorkflowInput {
                topic: None,
                workflow_name: name,
                runtime_variables: Some(variables),
                instance_identity: None,
                node_patch: {
                    let patches: serde_json::Map<String, serde_json::Value> = plan
                        .payloads
                        .iter()
                        .filter_map(|(id, payload)| {
                            let fields = [
                                "executionBackend",
                                "model",
                                "effort",
                                "agentSandbox",
                                "sandbox",
                            ]
                            .into_iter()
                            .filter_map(|key| {
                                payload
                                    .get(key)
                                    .map(|value| (key.to_owned(), value.clone()))
                            })
                            .collect::<serde_json::Map<_, _>>();
                            (!fields.is_empty()).then(|| {
                                (id.as_str().to_owned(), serde_json::Value::Object(fields))
                            })
                        })
                        .collect();
                    if patches.is_empty() {
                        None
                    } else {
                        Some(
                            WorkflowJsonObject::new(serde_json::Value::Object(patches))
                                .ok_or_else(|| LaunchError("invalid bound payloads".into()))?,
                        )
                    }
                },
                max_steps: None,
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            };
            let future = execution.launch(
                input,
                LaunchControls {
                    cancel: Some(cancellation.clone()),
                    session_started: Some(tx),
                },
            );
            tokio::pin!(future);
            let mut session = None;
            let mut progress = false;
            let mut stalled = false;
            let result = loop {
                tokio::select! {
                    value = &mut future => break value,
                    value = &mut rx, if session.is_none() => {
                        match value {
                            Ok(id) => session = Some(id),
                            Err(_) => {
                                cancellation.cancel();
                                let _ = future.await;
                                sink.send(DroneSignal::Event(DroneEvent::FailError))
                                    .await
                                    .map_err(|error| LaunchError(error.to_string()))?;
                                return Err(LaunchError("session start unavailable".into()));
                            }
                        }
                    },
                    event = event_rx.recv() => {
                        match event {
                            Ok(event) => {
                                if let Err(error) = forward_event(&sink, event, &mut progress, &mut stalled).await {
                                    cancellation.cancel();
                                    let _ = future.await;
                                    return Err(error);
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                                cancellation.cancel();
                                let _ = future.await;
                                return Err(LaunchError("runner event receiver lagged".into()));
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => return Err(LaunchError("runner event receiver closed".into())),
                        }
                    }
                }
            };
            while let Ok(event) = event_rx.try_recv() {
                forward_event(&sink, event, &mut progress, &mut stalled).await?;
            }
            if result
                .as_ref()
                .is_ok_and(|value| value.status == "cancelled")
                || (result.is_err() && cancellation.is_cancelled())
            {
                sink.send(DroneSignal::Event(DroneEvent::CancelTeardownConfirmed))
                    .await
                    .map_err(|e| LaunchError(e.to_string()))?;
                let path = root.join("output.json");
                std::fs::write(&path, b"null").map_err(|e| LaunchError(e.to_string()))?;
                return Ok(LaunchOutcome {
                    terminal: DroneTerminalStatus::Cancelled,
                    exit_code: None,
                    steps_completed: 0,
                    artifacts: vec![],
                    output: OutputPayload {
                        media_type: "application/json".into(),
                        path,
                    },
                });
            }
            let result = match result {
                Ok(result) => result,
                Err(error) => {
                    sink.send(DroneSignal::Event(DroneEvent::FailError))
                        .await
                        .map_err(|e| LaunchError(e.to_string()))?;
                    return Err(LaunchError(error.message));
                }
            };
            let id = noko_session::SessionId::new(&result.session_id)
                .map_err(|e| LaunchError(e.to_string()))?;
            let snapshot = execution
                .snapshot(&id)
                .map_err(|e| LaunchError(e.to_string()))?
                .ok_or_else(|| LaunchError("session snapshot unavailable".into()))?;
            let success = result.exit_code == 0;
            sink.send(DroneSignal::Event(if success {
                DroneEvent::CompleteOk
            } else {
                DroneEvent::FailError
            }))
            .await
            .map_err(|e| LaunchError(e.to_string()))?;
            let output = snapshot
                .executions
                .iter()
                .rev()
                .find_map(|e| e.accepted_output.as_ref())
                .cloned()
                .unwrap_or(serde_json::Value::Null);
            let path = root.join("output.json");
            std::fs::write(
                &path,
                super::sorted_json_bytes(&output).map_err(|e| LaunchError(e.to_string()))?,
            )
            .map_err(|e| LaunchError(e.to_string()))?;
            Ok(LaunchOutcome {
                terminal: if success {
                    DroneTerminalStatus::Completed
                } else {
                    DroneTerminalStatus::FailedError
                },
                exit_code: Some(result.exit_code),
                steps_completed: u32::try_from(snapshot.executions.len()).unwrap_or(u32::MAX),
                artifacts: vec![],
                output: OutputPayload {
                    media_type: "application/json".into(),
                    path,
                },
            })
        })
    }
    fn answer<'a>(
        &'a self,
        drone: DroneId,
        attempt: AttemptId,
        request_id: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> BoxFuture<'a, Result<(), LaunchError>> {
        Box::pin(async move {
            let bridge = self
                .interactions
                .lock()
                .map_err(|_| LaunchError("interaction registry unavailable".into()))?
                .get(&(drone, attempt))
                .cloned()
                .ok_or_else(|| LaunchError("attempt is not active".into()))?;
            let value = serde_json::to_value(answer).map_err(|e| LaunchError(e.to_string()))?;
            bridge
                .answer(&request_id.to_string(), value)
                .map_err(|e| LaunchError(e.to_string()))
        })
    }
}

struct ActiveRegistration<'a> {
    registry: &'a Mutex<HashMap<(DroneId, AttemptId), noko_runner::library_events::LibraryEvents>>,
    key: (DroneId, AttemptId),
}
impl Drop for ActiveRegistration<'_> {
    fn drop(&mut self) {
        if let Ok(mut registry) = self.registry.lock() {
            registry.remove(&self.key);
        }
    }
}

async fn forward_event(
    sink: &DroneEventSink,
    event: noko_runner::library_events::LibraryEvent,
    progress: &mut bool,
    stalled: &mut bool,
) -> Result<(), LaunchError> {
    use noko_runner::library_events::{Interaction, LibraryEvent};
    use noko_runner::stall::watchdog::WatchdogOutcome;
    let mut signals = Vec::new();
    match event {
        LibraryEvent::NodeStarted { .. } => {
            if !*progress {
                *progress = true;
                signals.push(DroneSignal::Event(DroneEvent::FirstProgress));
            }
            if *stalled {
                *stalled = false;
                signals.push(DroneSignal::Event(DroneEvent::StallRecovered));
            }
        }
        LibraryEvent::Question {
            request_id,
            interaction,
            ..
        } => {
            let kind = match interaction {
                Interaction::Question { prompt, options } => {
                    EscalationKind::Question { prompt, options }
                }
                Interaction::Permission { action, .. } => EscalationKind::Permission {
                    action_summary: action,
                },
            };
            let request_id = request_id
                .parse()
                .map_err(|_| LaunchError("invalid interaction identifier".into()))?;
            signals.push(DroneSignal::Escalation { request_id, kind });
        }
        LibraryEvent::Stall { outcome, .. } => {
            if matches!(
                outcome,
                WatchdogOutcome::Rerun
                    | WatchdogOutcome::HandoverRestart { .. }
                    | WatchdogOutcome::FailStalled
            ) {
                *stalled = true;
                signals.push(DroneSignal::Event(DroneEvent::StallDetected));
                if outcome == WatchdogOutcome::FailStalled {
                    signals.push(DroneSignal::Event(DroneEvent::WatchdogTick(
                        WatchdogBudget {
                            nudges_used: 0,
                            max_nudges: 0,
                            restarts_used: 0,
                            max_restarts: 0,
                        },
                    )));
                }
            }
        }
        _ => {}
    }
    for signal in signals {
        sink.send(signal)
            .await
            .map_err(|e| LaunchError(e.to_string()))?;
    }
    Ok(())
}

#[cfg(all(test, target_os = "macos"))]
#[path = "boundary_test.rs"]
mod boundary_test;

#[cfg(test)]
#[path = "launch_tests.rs"]
mod sandbox_tests;
