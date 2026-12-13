//! Composition and lifecycle of the local bot host.
use std::{path::Path, sync::Arc, time::Duration};

use noko_orchestrator::{
    host::{BotHostLease, HostGuard},
    inbox::{Inbox, InboxCommand},
    launcher::{LocalOnlyPlacement, PlacementPort, RemoteDroneExecutor},
    monitor::DroneSupervisor,
    output_ref::OutputStore,
    persona::Persona,
    state::DroneStore,
};
use tokio_util::sync::CancellationToken;

use super::{Composition, drones::LocalDroneLauncher};

/// Optional remote execution and placement adapters.
pub struct RemoteBundle {
    pub executor: Arc<dyn RemoteDroneExecutor>,
    pub placement: Arc<dyn PlacementPort>,
    pub(super) runtime: std::sync::Mutex<Option<super::mesh::MainRemoteRuntime>>,
}

/// Lifetime of a host.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostMode {
    Ephemeral,
    Persistent,
}

/// Host startup and execution errors.
#[derive(Debug, thiserror::Error)]
pub enum BotHostError {
    #[error("a bot host is already running")]
    HostAlreadyRunning,
    #[error("bot host error: {0}")]
    Other(String),
}

/// An owned host task. Await it to observe its shutdown result.
pub struct BotHostHandle {
    task: Option<tokio::task::JoinHandle<Result<(), BotHostError>>>,
    cancel: CancellationToken,
    coordinator: Option<noko_orchestrator::host::HostDispatchCoordinator>,
}
impl BotHostHandle {
    #[cfg(test)]
    pub(crate) fn failed_for_test() -> Self {
        Self {
            task: Some(tokio::spawn(async {
                Err(BotHostError::Other("simulated host failure".into()))
            })),
            cancel: CancellationToken::new(),
            coordinator: None,
        }
    }

    /// Whether the host task has already stopped.
    pub fn is_finished(&self) -> bool {
        self.task
            .as_ref()
            .is_none_or(tokio::task::JoinHandle::is_finished)
    }

    /// Take the host's unique autonomous dispatch coordinator.
    pub fn take_topic_coordinator(
        &mut self,
    ) -> Option<noko_orchestrator::host::HostDispatchCoordinator> {
        self.coordinator.take()
    }

    pub async fn join(mut self) -> Result<(), BotHostError> {
        self.task
            .take()
            .ok_or_else(|| BotHostError::Other("host task missing".into()))?
            .await
            .map_err(|e| BotHostError::Other(e.to_string()))?
    }
}
impl Drop for BotHostHandle {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

/// Local host entry point.
pub struct BotHost;
impl BotHost {
    pub async fn start(
        ctx: &Composition,
        remote: Option<Arc<RemoteBundle>>,
        mode: HostMode,
        cancel: CancellationToken,
    ) -> Result<BotHostHandle, BotHostError> {
        Self::start_with_turn_runner(ctx, remote, mode, cancel, None).await
    }

    /// Start with an explicitly supplied structured-turn runner.
    pub async fn start_with_turn_runner(
        ctx: &Composition,
        remote: Option<Arc<RemoteBundle>>,
        mode: HostMode,
        cancel: CancellationToken,
        runner: Option<Arc<dyn noko_orchestrator::launcher::TurnRunner>>,
    ) -> Result<BotHostHandle, BotHostError> {
        Self::start_with_scenario(ctx, remote, mode, cancel, runner, None).await
    }

    /// Start with a structured-turn runner and an optional local mock scenario.
    pub async fn start_with_scenario(
        ctx: &Composition,
        remote: Option<Arc<RemoteBundle>>,
        mode: HostMode,
        cancel: CancellationToken,
        runner: Option<Arc<dyn noko_orchestrator::launcher::TurnRunner>>,
        scenario: Option<std::path::PathBuf>,
    ) -> Result<BotHostHandle, BotHostError> {
        Self::start_with_scenario_and_handoff(ctx, remote, mode, cancel, runner, scenario, None)
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn start_with_scenario_and_handoff(
        ctx: &Composition,
        remote: Option<Arc<RemoteBundle>>,
        mode: HostMode,
        cancel: CancellationToken,
        runner: Option<Arc<dyn noko_orchestrator::launcher::TurnRunner>>,
        scenario: Option<std::path::PathBuf>,
        handoff: Option<Arc<super::serve::control::acp_registry::AcpRegistry>>,
    ) -> Result<BotHostHandle, BotHostError> {
        let mut guard = BotHostLease::try_acquire(&ctx.app_root)
            .map_err(other)?
            .ok_or(BotHostError::HostAlreadyRunning)?;
        let coordinator = guard.take_topic_coordinator();
        let persona_path = ctx.app_root.join("bot/persona.toml");
        if !persona_path.exists() {
            match Persona::write_default(&persona_path) {
                Ok(()) => {}
                Err(noko_orchestrator::persona::PersonaError::Io(e))
                    if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(other(e)),
            }
        }
        let _persona = Persona::load(&persona_path).map_err(other)?;
        let context = copy_context(ctx);
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task_cancel = cancel.clone();
        let task = tokio::task::spawn_blocking(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(other)?;
            runtime.block_on(run(
                context,
                remote,
                mode,
                task_cancel,
                guard,
                ready_tx,
                runner,
                scenario,
                handoff,
            ))
        });
        match ready_rx.await {
            Ok(Ok(())) => Ok(BotHostHandle {
                task: Some(task),
                cancel,
                coordinator,
            }),
            Ok(Err(error)) => {
                let _ = task.await;
                Err(error)
            }
            Err(_) => {
                let result = task.await.map_err(other)?;
                result?;
                Err(BotHostError::Other("host stopped during startup".into()))
            }
        }
    }
}

fn other(e: impl std::fmt::Display) -> BotHostError {
    BotHostError::Other(e.to_string())
}
fn copy_context(ctx: &Composition) -> Composition {
    ctx.clone()
}

fn open_inbox(root: &Path, clock: Arc<dyn noko_clock::Clock>) -> Result<Inbox, BotHostError> {
    let db = noko_orchestrator::db::open(&root.join("bot/orchestrator.sqlite"), clock.as_ref())
        .map_err(other)?;
    Inbox::new(db, clock).map_err(other)
}

#[allow(clippy::too_many_arguments)]
async fn run(
    ctx: Composition,
    remote: Option<Arc<RemoteBundle>>,
    mode: HostMode,
    cancel: CancellationToken,
    guard: HostGuard,
    ready: tokio::sync::oneshot::Sender<Result<(), BotHostError>>,
    runner: Option<Arc<dyn noko_orchestrator::launcher::TurnRunner>>,
    scenario: Option<std::path::PathBuf>,
    handoff: Option<Arc<super::serve::control::acp_registry::AcpRegistry>>,
) -> Result<(), BotHostError> {
    let remote = match remote {
        Some(remote) => Some(remote),
        None => match super::mesh::remote_executor(&ctx) {
            Ok(remote) => remote.map(Arc::new),
            Err(error) => {
                let _ = ready.send(Err(other(&error)));
                return Err(other(error));
            }
        },
    };
    let setup = || -> Result<_, BotHostError> {
        let clock = ctx.clock();
        let path = ctx.app_root.join("bot/orchestrator.sqlite");
        let db = || noko_orchestrator::db::open(&path, clock.as_ref()).map_err(other);
        let inbox = open_inbox(&ctx.app_root, clock.clone())?;
        let _tasks = super::stores::open_tasks(&ctx).map_err(other)?;
        let _knowledge = super::stores::open_knowledge(&ctx).map_err(other)?;
        let _search = super::stores::open_search(&ctx).map_err(other)?;
        let state = DroneStore::new(db()?, clock.clone(), ctx.redactor());
        let outputs =
            OutputStore::open_with_clock(&ctx.app_root, db()?, clock.clone()).map_err(other)?;
        let launcher = Arc::new(
            LocalDroneLauncher::new(
                copy_context(&ctx),
                ctx.cwd.clone(),
                scenario.clone(),
                Some(
                    OutputStore::open_with_clock(&ctx.app_root, db()?, clock.clone())
                        .map_err(other)?,
                ),
            )
            .with_handoff_registry(handoff.clone()),
        );
        let (alerts, alert_rx) = tokio::sync::mpsc::channel(128);
        let supervisor = DroneSupervisor::new(
            state,
            outputs,
            launcher.clone(),
            remote.as_ref().map(|r| r.executor.clone()),
            alerts.clone(),
            clock,
        );
        let _placement: Arc<dyn PlacementPort> = remote.as_ref().map_or_else(
            || Arc::new(LocalOnlyPlacement) as Arc<dyn PlacementPort>,
            |r| r.placement.clone(),
        );
        Ok((inbox, supervisor, alert_rx, alerts, launcher))
    };
    let (inbox, mut supervisor, alerts, alert_sender, launcher) = match setup() {
        Ok(value) => value,
        Err(e) => {
            let message = e.to_string();
            let _ = ready.send(Err(e));
            return Err(BotHostError::Other(message));
        }
    };
    if let Err(e) = supervisor.recover_on_start().await {
        let message = e.to_string();
        let _ = ready.send(Err(other(&message)));
        return Err(other(message));
    }
    let clock = ctx.clock();
    let orchestrator_path = ctx.app_root.join("bot/orchestrator.sqlite");
    let bot_path = ctx.app_root.join("bot/bot.sqlite");
    let odb = || noko_orchestrator::db::open(&orchestrator_path, clock.as_ref()).map_err(other);
    let bdb = || noko_bot::schema::open(&bot_path, clock.as_ref()).map_err(other);
    let tasks = super::stores::open_tasks(&ctx).map_err(other)?;
    let knowledge_store = Arc::new(super::stores::open_knowledge(&ctx).map_err(other)?);
    let search = super::stores::open_search(&ctx).map_err(other)?;
    let persona = Persona::load(ctx.app_root.join("bot/persona.toml")).map_err(other)?;
    let backend = match persona.default_vendor.as_str() {
        "codex" => noko_workflow::instance::Backend::CodexAgent,
        "claude-code" => noko_workflow::instance::Backend::ClaudeCodeAgent,
        "cursor-acp" => noko_workflow::instance::Backend::CursorCliAgent,
        "kiro-acp" => noko_workflow::instance::Backend::KiroAcpAgent,
        "muse-acp" => noko_workflow::instance::Backend::MuseAcpAgent,
        "pi-rpc" => noko_workflow::instance::Backend::PiRpcAgent,
        "openai" => noko_workflow::instance::Backend::OpenAi,
        "anthropic" => noko_workflow::instance::Backend::Anthropic,
        "gemini" => noko_workflow::instance::Backend::Gemini,
        _ => return Err(other("persona vendor is not supported by structured turns")),
    };
    let turns: Arc<dyn noko_orchestrator::launcher::TurnRunner> = runner.unwrap_or_else(|| {
        Arc::new(super::drones::CompositionTurnRunner::new(
            copy_context(&ctx),
            ctx.cwd.clone(),
            scenario,
            backend,
            persona.default_model.clone(),
        ))
    });
    let router = noko_orchestrator::router::RoutingQueue::new(
        turns.clone(),
        Duration::from_secs(persona.router_timeout_s),
    );
    let catalog = super::drones::CompositionWorkflowCatalog::from_composition(&ctx);
    let threads = Arc::new(
        noko_orchestrator::research::ResearchThreadStore::new(
            odb()?,
            clock.clone(),
            ctx.redactor(),
        )
        .map_err(other)?,
    );
    // Research runs use a dedicated supervisor so MainBot may retain its own
    // mutable supervisor while a research turn awaits its drone.
    let research_supervisor = DroneSupervisor::new(
        DroneStore::new(odb()?, clock.clone(), ctx.redactor()),
        OutputStore::open_with_clock(&ctx.app_root, odb()?, clock.clone()).map_err(other)?,
        launcher,
        None,
        alert_sender,
        clock.clone(),
    );
    let research_drones = noko_orchestrator::research::ResearchDrones::new(
        research_supervisor,
        OutputStore::open_with_clock(&ctx.app_root, odb()?, clock.clone()).map_err(other)?,
        Default::default(),
        Default::default(),
    );
    let research = noko_orchestrator::research::ResearchEngine {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &*knowledge_store,
        turns: turns.clone(),
        redactor: ctx.redactor(),
        drones: Some(&research_drones),
    };
    let distiller = noko_orchestrator::distill::Distiller::new(
        odb()?,
        threads.clone(),
        knowledge_store.clone(),
        turns.clone(),
        ctx.redactor(),
    )
    .map_err(other)?;
    let outputs =
        OutputStore::open_with_clock(&ctx.app_root, odb()?, clock.clone()).map_err(other)?;
    let drones = DroneStore::new(odb()?, clock.clone(), ctx.redactor());
    let placement: Arc<dyn PlacementPort> = remote.as_ref().map_or_else(
        || Arc::new(LocalOnlyPlacement) as Arc<dyn PlacementPort>,
        |r| r.placement.clone(),
    );
    let mut approval =
        noko_orchestrator::approval::ApprovalAuthority::new(odb()?, clock.as_ref(), ctx.redactor());
    let mut memory = noko_bot::memory::SqliteMemoryStore::new(bdb()?, ctx.redactor());
    let mut epochs = noko_bot::epochs::SqliteEpochStore::new(bdb()?, clock.clone(), ctx.redactor());
    let activity =
        noko_bot::activity::SqliteActivityStore::new(bdb()?, clock.clone(), ctx.redactor());
    use noko_bot::store::BotStore;
    let bots = noko_bot::store::SqliteBotStore::new(bdb()?, clock.clone());
    let main_id = bots
        .get_by_kind(noko_bot::ids::BotKind::Main)
        .map_err(other)?
        .ok_or_else(|| other("main bot is missing"))?
        .id;
    let epoch = epochs
        .current(main_id)
        .map_err(other)?
        .ok_or_else(|| other("main bot epoch is missing"))?
        .epoch;
    let git = noko_orchestrator::send::GitMetadata {
        executable: git_executable_for_ctx(&ctx).ok_or_else(|| other("git not found in PATH"))?,
        environment: ctx.env.clone(),
    };
    let worktree_root = ctx.app_root.join("bot/worktrees");
    noko_fsafe::ensure_private_dir(&worktree_root, &Default::default()).map_err(other)?;
    let worktrees = noko_orchestrator::worktree::WorktreeManager::new(
        git.executable.clone(),
        noko_fsafe::Root::open(&worktree_root, true, None).map_err(other)?,
        ctx.env.clone(),
    )
    .map_err(other)?;
    let mut main = noko_orchestrator::send::MainBot {
        topics: &tasks,
        router: &router,
        turns: turns.as_ref(),
        pending: Default::default(),
        catalog: &catalog,
        research: &research,
        outputs: &outputs,
        drones: &drones,
        placement: placement.as_ref(),
        worktrees: Some(&worktrees),
        worktree_root: Some(&worktree_root),
        git: &git,
        supervisor: &mut supervisor,
        approval: &mut approval,
        persona: &persona,
        host_policy: Default::default(),
        workflow_policy: Default::default(),
        memory: &mut memory,
        epochs: &mut epochs,
        receipts: &[],
        activity: &activity,
        bot_id: main_id,
        epoch,
    };
    let (batch_tx, mut batch_rx) = tokio::sync::mpsc::channel(128);
    let coalescer = tokio::spawn(async move {
        noko_orchestrator::coalesce::AlertCoalescer::default()
            .run(alerts, batch_tx)
            .await
    });
    let remote_cancel = CancellationToken::new();
    let runtime = remote
        .as_ref()
        .and_then(|bundle| bundle.runtime.lock().ok()?.take());
    let (node_task, refresh_task, mut remote_signals) = if let Some(runtime) = runtime {
        let (node, refresh, signals) = runtime.start(remote_cancel.clone());
        (Some(node), Some(refresh), Some(signals))
    } else {
        (None, None, None)
    };
    let _ = ready.send(Ok(()));
    // Grace period permits an ephemeral caller to submit after startup.
    let mut idle = tokio::time::Instant::now() + Duration::from_millis(500);
    let mut final_claim = None;
    let mut transcript = String::new();
    let mut receipts = Vec::new();
    loop {
        if cancel.is_cancelled() && final_claim.is_none() {
            break;
        }
        let entry = match final_claim.take() {
            Some(entry) => Some(entry),
            None => inbox.claim_next(guard.host_id()).map_err(other)?,
        };
        if let Some(entry) = entry {
            idle = tokio::time::Instant::now() + Duration::from_millis(500);
            if let InboxCommand::Send(request) = &entry.command {
                if guard
                    .reject_unenforceable_budget(&inbox, &entry)
                    .map_err(other)?
                {
                    continue;
                }
                use noko_orchestrator::inbox::Placement;
                let (force_local, pin) = match &request.placement {
                    Placement::Auto => (false, None),
                    Placement::Local => (true, None),
                    Placement::Node(node) => (false, Some(node.clone())),
                };
                let instruction = noko_orchestrator::send::SendInstruction {
                    instruction: request.text.clone(),
                    topic: request.topic.clone(),
                    git_root: None,
                    cwd: request.cwd.clone(),
                    workflow_hint: request.workflow_hint.clone(),
                    followup_of: request.after.to_vec(),
                    params: serde_json::json!({}),
                    force_local,
                    pin,
                };
                let drone_id = inbox.drone_for_dispatch(entry.id).map_err(other)?;
                let outcome = main.send_with_drone_id(instruction, drone_id).await;
                transcript.push_str(&request.text);
                transcript.push('\n');
                let outcome = outcome.map(send_result);
                if let Ok(value) = &outcome {
                    transcript.push_str(&value.to_string());
                    transcript.push('\n');
                }
                let rotation = main.rotate_epoch_if_needed(&transcript, &receipts, &[]);
                if matches!(rotation, Ok(true)) {
                    transcript.clear();
                    receipts.clear();
                }
                let result = outcome.and_then(|value| rotation.map(|_| value));
                match result {
                    Ok(value) => inbox
                        .complete(entry.id, guard.host_id(), &value)
                        .map_err(other)?,
                    Err(e) => inbox
                        .fail(entry.id, guard.host_id(), &e.to_string())
                        .map_err(other)?,
                }
                continue;
            }
            if let InboxCommand::ContinueApproved { proposal } = &entry.command {
                let result = match approved_token(&orchestrator_path, clock.as_ref(), *proposal) {
                    Ok(token) => main
                        .continue_after_approval(*proposal, &token)
                        .await
                        .map(send_result)
                        .map_err(|e| e.to_string()),
                    Err(e) => Err(e.to_string()),
                };
                match result {
                    Ok(value) => inbox
                        .complete(entry.id, guard.host_id(), &value)
                        .map_err(other)?,
                    Err(error) => inbox
                        .fail(entry.id, guard.host_id(), &error)
                        .map_err(other)?,
                }
                continue;
            }
            if let InboxCommand::Research {
                question,
                topic,
                thread,
            } = &entry.command
            {
                let chosen = match (topic, thread) {
                    (Some(topic), _) => Ok(topic.clone()),
                    (None, Some(thread)) => threads
                        .get(*thread)
                        .map_err(|e| e.to_string())
                        .and_then(|v| {
                            v.map(|t| t.topic)
                                .ok_or_else(|| "research thread not found".to_owned())
                        }),
                    (None, None) => {
                        noko_tasks::TopicId::new("topic:general").map_err(|e| e.to_string())
                    }
                };
                let result = match chosen {
                    Ok(topic) => research.ask(*thread, &topic, question, std::slice::from_ref(&topic)).await.map(|turn| serde_json::json!({"thread_ref": turn.thread_ref, "answer_markdown": turn.answer_markdown, "citations": turn.citations, "drone_refs": turn.drone_refs})).map_err(|e| e.to_string()),
                    Err(e) => Err(e),
                };
                match result {
                    Ok(value) => inbox
                        .complete(entry.id, guard.host_id(), &value)
                        .map_err(other)?,
                    Err(e) => inbox.fail(entry.id, guard.host_id(), &e).map_err(other)?,
                }
                continue;
            }
            if let InboxCommand::ResearchClose { thread } = &entry.command {
                match threads.close(*thread, &*knowledge_store, &distiller) {
                    Ok(note) => inbox
                        .complete(
                            entry.id,
                            guard.host_id(),
                            &serde_json::json!({"note_id": note.0.to_string()}),
                        )
                        .map_err(other)?,
                    Err(e) => inbox
                        .fail(entry.id, guard.host_id(), &e.to_string())
                        .map_err(other)?,
                }
                continue;
            }
            if let InboxCommand::ResearchPromote { thread, title } = &entry.command {
                match noko_orchestrator::research::promote(
                    &threads,
                    &*knowledge_store,
                    &tasks,
                    &inbox,
                    *thread,
                    title,
                ) {
                    Ok(item) => inbox
                        .complete(
                            entry.id,
                            guard.host_id(),
                            &serde_json::json!({"work_item_id": item.0}),
                        )
                        .map_err(other)?,
                    Err(e) => inbox
                        .fail(entry.id, guard.host_id(), &e.to_string())
                        .map_err(other)?,
                }
                continue;
            }
            match guard
                .dispatch_control(&inbox, main.supervisor, &entry)
                .await
            {
                Ok(true) => {}
                Ok(false) => inbox
                    .fail(entry.id, guard.host_id(), "command handler is unavailable")
                    .map_err(other)?,
                Err(e) => inbox
                    .fail(entry.id, guard.host_id(), &e.to_string())
                    .map_err(other)?,
            }
            continue;
        }
        if let Ok(Some(result)) =
            tokio::time::timeout(Duration::from_millis(1), main.supervisor.join_next()).await
        {
            if let Err(error) = result {
                activity
                    .append(
                        main_id,
                        main.epoch,
                        noko_bot::activity::ActivityKind::BotMessage,
                        &format!("Drone monitor failed: {error}"),
                    )
                    .map_err(other)?;
            }
            receipts.extend(main.collect_receipts().await.map_err(other)?);
            if receipts.len() > 64 {
                receipts.drain(..receipts.len() - 64);
            }
        }
        if mode == HostMode::Ephemeral
            && main.supervisor.active_count().await == 0
            && tokio::time::Instant::now() >= idle
        {
            // Serialize the final empty check and lease release with submissions.
            let lock = submission_lock(&ctx.app_root).await?;
            if let Some(entry) = inbox.claim_next(guard.host_id()).map_err(other)? {
                final_claim = Some(entry);
                lock.unlock().map_err(other)?;
                continue;
            }
            drop(guard);
            lock.unlock().map_err(other)?;
            break;
        }
        guard.heartbeat().map_err(other)?;
        tokio::select! {
            _ = cancel.cancelled() => break,
            _ = tokio::time::sleep(Duration::from_millis(50)) => {},
            signal = async {
                match &mut remote_signals {
                    Some(receiver) => receiver.recv().await,
                    None => std::future::pending().await,
                }
            } => {
                if let Some((id, attempt, signal)) = signal {
                    if let Err(error) = main.supervisor.ingest_remote_signal(id, attempt, signal).await {
                        eprintln!("mesh signal delivery failed: {error}");
                    }
                } else {
                    remote_signals = None;
                }
            },
            batch = batch_rx.recv() => {
                if let Some(batch) = batch {
                    for alert in batch {
                        activity.append(main_id, main.epoch, noko_bot::activity::ActivityKind::NeedsYou, &format!("{:?} ({})", alert.kind, alert.drone_id)).map_err(other)?;
                    }
                }
            },
        }
    }
    let final_epoch = main.epoch;
    remote_cancel.cancel();
    if let Some(task) = node_task {
        task.await.map_err(other)?.map_err(other)?;
    }
    if let Some(task) = refresh_task {
        task.await.map_err(other)?;
    }
    drop(main);
    drop(supervisor);
    drop(research);
    drop(research_drones);
    while let Some(batch) = batch_rx.recv().await {
        for alert in batch {
            activity
                .append(
                    main_id,
                    final_epoch,
                    noko_bot::activity::ActivityKind::NeedsYou,
                    &format!("{:?} ({})", alert.kind, alert.drone_id),
                )
                .map_err(other)?;
        }
    }
    coalescer.await.map_err(other)?;
    Ok(())
}

/// Submit to the running host, or start a local ephemeral host first.
pub async fn submit_or_host(
    ctx: &Composition,
    cmd: InboxCommand,
) -> Result<(noko_orchestrator::ids::InboxId, Option<BotHostHandle>), BotHostError> {
    noko_fsafe::ensure_private_dir(&ctx.app_root.join("bot"), &Default::default())
        .map_err(other)?;
    let lock = submission_lock(&ctx.app_root).await?;
    let detach_only = matches!(&cmd, InboxCommand::Send(instruction) if instruction.detach);
    if detach_only && !persistent_host(ctx).map_err(other)? {
        return Err(BotHostError::Other(
            "detach requires a persistent host".into(),
        ));
    }
    let inbox = open_inbox(&ctx.app_root, ctx.clock())?;
    let mut key = [0_u8; 16];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut key)
        .map_err(|_| BotHostError::Other("could not generate an inbox key".into()))?;
    let key = key
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    let id = inbox.submit(&key, &cmd).map_err(other)?;
    let host = if detach_only {
        None
    } else {
        let scenario = super::serve::bots_config(ctx).map_err(other)?.1;
        match BotHost::start_with_scenario(
            ctx,
            None,
            HostMode::Ephemeral,
            CancellationToken::new(),
            None,
            scenario,
        )
        .await
        {
            Ok(host) => Some(host),
            Err(BotHostError::HostAlreadyRunning) => None,
            Err(e) => return Err(e),
        }
    };
    lock.unlock().map_err(other)?;
    Ok((id, host))
}

async fn submission_lock(root: &Path) -> Result<noko_flock::LockFile, BotHostError> {
    let lock = noko_flock::LockFile::open(&root.join("bot/submission.lock")).map_err(other)?;
    lock.lock_async(
        noko_flock::LockMode::Exclusive,
        Duration::from_millis(10),
        CancellationToken::new(),
    )
    .await
    .map_err(other)?;
    Ok(lock)
}

fn send_result(outcome: noko_orchestrator::send::SendOutcome) -> serde_json::Value {
    use noko_orchestrator::send::SendOutcome;
    match outcome {
        SendOutcome::DroneDispatched {
            drone_id,
            topic,
            placement,
            output_ref,
        } => {
            serde_json::json!({"drone_id": drone_id, "topic": topic, "placement": format!("{placement:?}"), "output_ref": output_ref})
        }
        SendOutcome::ResearchHandedOff { thread_ref, topic } => {
            serde_json::json!({"thread_ref": thread_ref, "topic": topic})
        }
        SendOutcome::ApprovalRequired {
            proposal_id,
            preview,
        } => serde_json::json!({"proposal_id": proposal_id, "preview": preview}),
    }
}

fn approved_token(
    path: &Path,
    clock: &dyn noko_clock::Clock,
    proposal: noko_orchestrator::ids::ProposalId,
) -> Result<noko_orchestrator::caps::ApprovalToken, BotHostError> {
    use noko_orchestrator::caps::{ApprovalIssuer, ApprovalToken, LaunchDigest};
    let db = noko_orchestrator::db::open(path, clock).map_err(other)?;
    let (grant_id, digest): (String, String) = db.connection().query_row(
        "SELECT t.grant_id, t.digest FROM proposals p JOIN approval_tokens t ON t.digest=p.digest AND t.origin=p.origin WHERE p.proposal_id=?1 AND p.status='Approved' AND t.issuer='Human' AND t.revoked=0 ORDER BY t.rowid DESC LIMIT 1",
        [proposal.to_string()], |row| Ok((row.get(0)?, row.get(1)?)),
    ).map_err(other)?;
    Ok(ApprovalToken {
        grant_id,
        digest: LaunchDigest(digest),
        revoked: false,
        issuer: ApprovalIssuer::Human,
    })
}

/// Resolve Git from `[tools].git_executable` in `config.toml` or fallback to `PATH`.
pub(super) fn git_executable_for_ctx(ctx: &Composition) -> Option<std::path::PathBuf> {
    if let Ok(Some(configured)) = ctx.git_executable() {
        return Some(configured);
    }
    git_executable(&ctx.env)
}

/// Resolve Git from the explicitly supplied process environment.
pub(super) fn git_executable(
    environment: &std::collections::BTreeMap<String, String>,
) -> Option<std::path::PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    std::env::split_paths(environment.get("PATH")?)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join("git"))
        .find(|path| {
            path.metadata().is_ok_and(|metadata| {
                metadata.is_file() && metadata.permissions().mode() & 0o111 != 0
            })
        })
}

pub(crate) fn persistent_host(ctx: &Composition) -> Result<bool, String> {
    if !noko_orchestrator::host::is_host_running(&ctx.app_root).map_err(|e| e.to_string())? {
        return Ok(false);
    }
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let marker = match noko_fsafe::read_private(&ctx.app_root.join("bot/host.mode"), 128, &check) {
        Ok(value) => value,
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            return Ok(false);
        }
        Err(e) => return Err(e.to_string()),
    };
    let clock = ctx.clock();
    let db = noko_orchestrator::db::open(
        &ctx.app_root.join("bot/orchestrator.sqlite"),
        clock.as_ref(),
    )
    .map_err(|e| e.to_string())?;
    let id: String = db
        .connection()
        .query_row("SELECT host_id FROM bot_host_lease", [], |row| row.get(0))
        .map_err(|e| e.to_string())?;
    Ok(marker == id.as_bytes())
}
