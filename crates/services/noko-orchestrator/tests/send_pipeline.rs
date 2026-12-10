use noko_orchestrator::{
    ids::{DroneId, OutputRefId},
    launcher::{LocalOnlyPlacement, PlacementRequest},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    send::{epoch_should_rotate, handover_digest, select_placement},
};
use noko_tasks::{TopicConfig, TopicId, TopicKind};

fn topic() -> TopicConfig {
    TopicConfig {
        id: TopicId::new("topic:test").unwrap(),
        kind: TopicKind::General,
        memory_id: "topic-test".into(),
        delegatable_tags: vec![],
        allow_delegate_nodes: None,
        sandbox_ceiling: Default::default(),
        preferred_workflows: vec![],
        autonomous_pool: None,
    }
}

#[test]
fn placement_helper_rejects_unavailable_pin() {
    let request = PlacementRequest {
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        topic: topic(),
        required_tags: vec![],
        required_capabilities: vec![],
        required_vendors: vec![],
        local_vendors: vec![],
        local_capabilities: vec![],
        lightweight: true,
        pin: Some("remote-node".into()),
        force_local: false,
        exclude: vec![],
    };
    assert!(select_placement(&LocalOnlyPlacement, &request).is_err());
}

#[test]
fn epoch_budget_helper_at_threshold() {
    assert!(!epoch_should_rotate(&"a".repeat(296), 100));
    assert!(epoch_should_rotate(&"a".repeat(300), 100));
    assert!(epoch_should_rotate(&"a".repeat(304), 100));
}

#[test]
fn handover_helper_uses_typed_receipts() {
    let receipt = DroneCompletionReceipt {
        drone_id: DroneId::try_from(uuid::Uuid::now_v7()).unwrap(),
        topic: TopicId::new("topic:test").unwrap(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::now_v7()).unwrap(),
    };
    let value = handover_digest(&[receipt], &[]);
    assert_eq!(value["receipts"].as_array().unwrap().len(), 1);
    assert_eq!(value["decisions"].as_array().unwrap().len(), 0);
}

#[test]
fn topic_helper_matches_canonical_git_root() {
    use noko_orchestrator::send::resolve_topic;
    use noko_tasks::{SqliteTaskStore, TaskStore, WorkspaceSyncMode};
    use std::sync::Arc;

    // Outside any checkout: the slice TMPDIR lives below the worktree, and the
    // metadata probe passes only PATH and HOME, so the negative case needs a
    // root with no enclosing repository.
    let dir = tempfile::Builder::new()
        .prefix("nk-sp-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    std::fs::create_dir(&repo).unwrap();
    let store =
        SqliteTaskStore::open(&root.join("tasks.db"), Arc::new(noko_clock::SystemClock)).unwrap();
    let config = TopicConfig {
        id: TopicId::new("topic:repo").unwrap(),
        kind: TopicKind::GitRepo {
            root_path: repo.clone(),
            default_remote: None,
            sync_mode: WorkspaceSyncMode::PreSyncedCheckout,
        },
        memory_id: "topic-repo".into(),
        delegatable_tags: vec![],
        allow_delegate_nodes: None,
        sandbox_ceiling: Default::default(),
        preferred_workflows: vec![],
        autonomous_pool: None,
    };
    store.create_topic(config.clone()).unwrap();
    assert_eq!(resolve_topic(&store, None, Some(&repo)).unwrap(), config);
}

#[tokio::test]
async fn git_metadata_discovers_nested_working_directory() {
    use noko_orchestrator::send::GitMetadata;
    use std::{collections::BTreeMap, path::PathBuf, process::Command};

    // Outside any checkout: the slice TMPDIR lives below the worktree and the
    // metadata probe passes only PATH and HOME, so the negative case needs a
    // root with no enclosing repository.
    let dir = tempfile::Builder::new()
        .prefix("nk-sp-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = root.join("repo");
    std::fs::create_dir(&repo).unwrap();
    assert!(
        Command::new("/usr/bin/git")
            .args(["init", "--quiet"])
            .current_dir(&repo)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &root)
            .status()
            .unwrap()
            .success()
    );
    let nested = repo.join("nested");
    std::fs::create_dir(&nested).unwrap();
    let git = GitMetadata {
        executable: PathBuf::from("/usr/bin/git"),
        environment: BTreeMap::from([
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.to_string_lossy().into_owned()),
        ]),
    };
    assert_eq!(
        git.root(&nested).await.unwrap(),
        Some(repo.canonicalize().unwrap())
    );
    assert_eq!(git.root(&root).await.unwrap(), None);
}

async fn run_send_case(case: &str) {
    use noko_bot::{
        activity::SqliteActivityStore, epochs::SqliteEpochStore, memory::SqliteMemoryStore, schema,
    };
    use noko_orchestrator::{
        approval::ApprovalAuthority,
        db,
        knowledge_bot::{KnowledgeBot, ResearchThreadStore},
        launcher::{CatalogEntry, WorkflowCatalogPort, testing::ScriptedTurnRunner},
        monitor::DroneSupervisor,
        output_ref::OutputStore,
        persona::Persona,
        router::RoutingQueue,
        send::{GitMetadata, MainBot, SendInstruction, SendOutcome},
        state::DroneStore,
    };
    use noko_tasks::{SqliteTaskStore, TaskStore};
    use serde_json::{Value, json};
    use std::{
        collections::{BTreeMap, HashMap},
        path::PathBuf,
        sync::Arc,
        time::Duration,
    };
    struct TestCatalog;
    impl WorkflowCatalogPort for TestCatalog {
        fn list(&self) -> Vec<CatalogEntry> {
            vec![]
        }
        fn load(&self, id: &str) -> Option<(Value, String)> {
            (id == "registered").then(|| {
                (
                    noko_orchestrator::archetypes::Archetypes::load()
                        .unwrap()
                        .get(noko_orchestrator::archetypes::ArchetypeKind::ReadonlyQa)
                        .clone(),
                    String::new(),
                )
            })
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let clock = Arc::new(noko_clock::SystemClock);
    let orch = root.join("orch/service.db");
    let bot_db = root.join("bot/service.db");
    let tasks = SqliteTaskStore::open(&root.join("tasks.db"), clock.clone()).unwrap();
    tasks.create_topic(topic()).unwrap();
    let inferred_repo = root.join("inferred-repo");
    if matches!(case, "worktree" | "spawn_failure") {
        let source = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        assert!(
            std::process::Command::new("/usr/bin/git")
                .args([
                    "-c",
                    "core.hooksPath=/dev/null",
                    "clone",
                    "--quiet",
                    "--shared"
                ])
                .arg(source)
                .arg(&inferred_repo)
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &root)
                .status()
                .unwrap()
                .success()
        );
        let mut config = topic();
        config.id = TopicId::new("topic:repo").unwrap();
        config.memory_id = "topic-repo".into();
        config.kind = TopicKind::GitRepo {
            root_path: inferred_repo.clone(),
            default_remote: None,
            sync_mode: noko_tasks::WorkspaceSyncMode::PreSyncedCheckout,
        };
        tasks.create_topic(config).unwrap();
    }
    if case == "infer" {
        std::fs::create_dir(&inferred_repo).unwrap();
        assert!(
            std::process::Command::new("/usr/bin/git")
                .args(["init", "--quiet"])
                .current_dir(&inferred_repo)
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &root)
                .status()
                .unwrap()
                .success()
        );
        std::fs::create_dir(inferred_repo.join("nested")).unwrap();
        let mut config = topic();
        config.id = TopicId::new("topic:repo").unwrap();
        config.memory_id = "topic-repo".into();
        config.kind = TopicKind::GitRepo {
            root_path: inferred_repo.clone(),
            default_remote: None,
            sync_mode: noko_tasks::WorkspaceSyncMode::PreSyncedCheckout,
        };
        tasks.create_topic(config).unwrap();
    }
    let turns = Arc::new(ScriptedTurnRunner::default());
    if case != "hint" {
        let (kind, archetype, generate) = match case {
            "question" => ("Question", Value::Null, false),
            "generated" | "drift" => ("Task", Value::Null, true),
            "worktree" | "spawn_failure" => ("Task", json!("code-task"), false),
            _ => ("Task", json!("readonly-qa"), false),
        };
        turns.results.lock().unwrap().push_back(Ok(json!({"kind":kind,"archetype":archetype,"workflow_hint":null,"generate":generate,"followup_of":[],"needs_mutation":generate})));
        if generate {
            let definition = noko_orchestrator::archetypes::Archetypes::load()
                .unwrap()
                .get(noko_orchestrator::archetypes::ArchetypeKind::CodeTask)
                .clone();
            turns.results.lock().unwrap().push_back(Ok(definition));
        }
    }
    let router = RoutingQueue::new(turns.clone(), Duration::from_secs(1));
    let threads = ResearchThreadStore::new(
        db::open(&orch, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    )
    .unwrap();
    let knowledge_store = noko_knowledge::SqliteKnowledgeStore::open(
        root.join("knowledge.db"),
        noko_fsafe::Root::open(&root, true, None).unwrap(),
        noko_redact::Redactor::new(),
        clock.clone(),
    )
    .unwrap();
    let search = noko_search::SearchIndex::open(&root).unwrap();
    let knowledge = KnowledgeBot {
        threads: &threads,
        search: &search,
        tasks: &tasks,
        knowledge: &knowledge_store,
        turns: turns.clone(),
        redactor: noko_redact::Redactor::new(),
        drones: None,
    };
    let store = DroneStore::new(
        db::open(&orch, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let supervisor_store = DroneStore::new(
        db::open(&orch, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let mut outputs =
        OutputStore::open(&root.join("orch"), db::open(&orch, clock.as_ref()).unwrap()).unwrap();
    let supervisor_outputs =
        OutputStore::open(&root.join("orch"), db::open(&orch, clock.as_ref()).unwrap()).unwrap();
    let context_output = root.join("output.txt");
    if case == "context" {
        std::fs::write(&context_output, "SENTINEL_OUTPUT_BODY").unwrap();
    }
    let launcher = Arc::new(CaptureLauncher {
        plans: Default::default(),
        output: (case == "context").then_some(context_output),
    });
    let (alerts, _receiver) = tokio::sync::mpsc::channel(8);
    let mut supervisor = DroneSupervisor::new(
        supervisor_store,
        supervisor_outputs,
        launcher.clone(),
        None,
        alerts,
        clock.clone(),
    );
    let mut approval = ApprovalAuthority::new(
        db::open(&orch, clock.as_ref()).unwrap(),
        clock.as_ref(),
        noko_redact::Redactor::new(),
    );
    let mut memory = SqliteMemoryStore::new(
        schema::open(&bot_db, clock.as_ref()).unwrap(),
        noko_redact::Redactor::new(),
    );
    let mut epochs = SqliteEpochStore::new(
        schema::open(&bot_db, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let activity = SqliteActivityStore::new(
        schema::open(&bot_db, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let git = GitMetadata {
        executable: PathBuf::from("/usr/bin/git"),
        environment: BTreeMap::from([
            ("PATH".into(), "/usr/bin:/bin".into()),
            ("HOME".into(), root.to_string_lossy().into_owned()),
        ]),
    };
    let worktree_dir = root.join("worktrees");
    std::fs::create_dir(&worktree_dir).unwrap();
    let manager = noko_orchestrator::worktree::WorktreeManager::new(
        PathBuf::from("/usr/bin/git"),
        noko_fsafe::Root::open(&worktree_dir, true, None).unwrap(),
        git.environment.clone(),
    )
    .unwrap();
    let persona = Persona {
        default_model: "test-model".into(),
        ..Persona::default()
    };
    let followup = if matches!(case, "followup" | "cross_topic") {
        use noko_orchestrator::{
            caps::{LaunchDigest, WorkflowOrigin},
            receipt::{DroneCompletionReceipt, DroneTerminalStatus},
            state::{DroneRecord, DroneState, Placement},
        };
        let id = uuid::Uuid::now_v7().try_into().unwrap();
        let attempt = 1_u64.try_into().unwrap();
        let previous_topic = if case == "cross_topic" {
            TopicId::new("topic:other").unwrap()
        } else {
            topic().id
        };
        let receipt = DroneCompletionReceipt {
            drone_id: id,
            topic: previous_topic.clone(),
            status: DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
            output_ref: uuid::Uuid::now_v7().try_into().unwrap(),
        };
        let output_ref = outputs
            .commit(
                id,
                attempt,
                &previous_topic,
                "text/plain",
                &b"synthetic output"[..],
                100,
                receipt,
            )
            .unwrap();
        store
            .create(&DroneRecord {
                id,
                topic: previous_topic,
                attempt,
                state: DroneState::Completed,
                placement: Placement::Local,
                origin: WorkflowOrigin::Registered,
                launch_digest: LaunchDigest("unused".into()),
                output_ref: Some(output_ref),
                followups: vec![],
                worktree: None,
                created_at: String::new(),
                updated_at: String::new(),
            })
            .unwrap();
        Some((id, output_ref))
    } else {
        None
    };
    let mut bot = MainBot {
        topics: &tasks,
        router: &router,
        turns: turns.as_ref(),
        pending: HashMap::new(),
        catalog: &TestCatalog,
        knowledge: &knowledge,
        outputs: &outputs,
        drones: &store,
        placement: &LocalOnlyPlacement,
        worktrees: Some(&manager),
        worktree_root: Some(&worktree_dir),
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
        bot_id: uuid::Uuid::now_v7().try_into().unwrap(),
        epoch: 0_u64.try_into().unwrap(),
    };
    if case == "epoch" {
        let threshold = usize::try_from(bot.persona.context_window_tokens * 3).unwrap();
        assert!(
            !bot.rotate_epoch_if_needed(&"x".repeat(threshold - 4), &[], &[])
                .unwrap()
        );
        let receipt = DroneCompletionReceipt {
            drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
            topic: topic().id,
            status: DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
            output_ref: uuid::Uuid::now_v7().try_into().unwrap(),
        };
        let decision = noko_orchestrator::send::HandoverDecision::Dispatched {
            drone_id: receipt.drone_id,
        };
        assert!(
            bot.rotate_epoch_if_needed(
                &"x".repeat(threshold),
                std::slice::from_ref(&receipt),
                std::slice::from_ref(&decision)
            )
            .unwrap()
        );
        let epoch = bot.epochs.current(bot.bot_id).unwrap().unwrap();
        assert_eq!(epoch.reason, noko_bot::epochs::EpochReason::ContextBudget);
        let handover: serde_json::Value = serde_json::from_str(&epoch.handover_digest).unwrap();
        assert_eq!(
            handover,
            noko_orchestrator::send::handover_digest(&[receipt], &[decision])
        );
        assert!(
            bot.rotate_epoch_if_needed(&"x".repeat(threshold + 4), &[], &[])
                .unwrap()
        );
        return;
    }
    let request = SendInstruction {
        instruction: "What is this?".into(),
        topic: if matches!(case, "worktree" | "spawn_failure") {
            Some(TopicId::new("topic:repo").unwrap())
        } else {
            (case != "infer").then(|| topic().id)
        },
        git_root: None,
        cwd: (case == "infer").then(|| inferred_repo.join("nested")),
        workflow_hint: (case == "hint").then(|| "registered".into()),
        followup_of: followup.iter().map(|(id, _)| *id).collect(),
        params: json!({"version": 1}),
        force_local: false,
        pin: (case == "pinned").then(|| "unavailable".into()),
    };
    let dispatch_id = uuid::Uuid::now_v7().try_into().unwrap();
    let result = bot.send_with_drone_id(request.clone(), dispatch_id).await;
    if matches!(case, "question" | "generated") {
        let replay = bot.send_with_drone_id(request, dispatch_id).await.unwrap();
        match (result.as_ref().unwrap(), replay) {
            (
                SendOutcome::ResearchHandedOff {
                    thread_ref: first, ..
                },
                SendOutcome::ResearchHandedOff {
                    thread_ref: second, ..
                },
            ) => assert_eq!(*first, second),
            (
                SendOutcome::ApprovalRequired {
                    proposal_id: first, ..
                },
                SendOutcome::ApprovalRequired {
                    proposal_id: second,
                    ..
                },
            ) => {
                assert_eq!(*first, second);
                let db = db::open(&orch, clock.as_ref()).unwrap();
                let count: i64 = db
                    .connection()
                    .query_row("SELECT count(*) FROM proposals", [], |r| r.get(0))
                    .unwrap();
                assert_eq!(count, 1);
            }
            _ => panic!("replay changed outcome"),
        }
    }
    match case {
        "question" => {
            let SendOutcome::ResearchHandedOff {
                thread_ref,
                topic: selected,
            } = result.unwrap()
            else {
                panic!("expected research handoff")
            };
            assert_eq!(selected, topic().id);
            assert_eq!(threads.turns(thread_ref).unwrap()[0].text, "What is this?");
        }
        "pinned" => assert!(result.unwrap_err().to_string().contains("no eligible")),
        "cross_topic" => assert!(result.unwrap_err().to_string().contains("follow-up")),
        "generated" | "drift" | "worktree" | "spawn_failure" => {
            use noko_clock::Clock;
            use noko_orchestrator::approval::ProposalDecision;
            let SendOutcome::ApprovalRequired { proposal_id, .. } = result.unwrap() else {
                panic!("expected approval")
            };
            let token = bot
                .approval
                .decide(proposal_id, ProposalDecision::Approve, clock.now())
                .unwrap()
                .unwrap();
            if case == "spawn_failure" {
                let pending = bot.pending.get(&proposal_id).unwrap();
                let noko_orchestrator::caps::WorkspaceSnapshot::Worktree { path, branch, .. } =
                    &pending.plan.workspace
                else {
                    panic!("expected worktree")
                };
                let path = path.clone();
                let branch = branch.clone();
                let database = db::open(&orch, clock.as_ref()).unwrap();
                database.connection().execute_batch("CREATE TRIGGER reject_drone BEFORE INSERT ON drones BEGIN SELECT RAISE(FAIL, 'injected failure'); END;").unwrap();
                assert!(
                    bot.continue_after_approval(proposal_id, &token)
                        .await
                        .is_err()
                );
                assert!(!path.exists());
                let output = std::process::Command::new("/usr/bin/git")
                    .args(["branch", "--list", &branch])
                    .current_dir(&inferred_repo)
                    .output()
                    .unwrap();
                assert!(output.status.success());
                assert!(output.stdout.is_empty());
            } else if case == "drift" {
                bot.pending.get_mut(&proposal_id).unwrap().request.params = json!({"version":2});
                assert!(
                    bot.continue_after_approval(proposal_id, &token)
                        .await
                        .unwrap_err()
                        .to_string()
                        .contains("drift")
                );
                assert!(!bot.pending.contains_key(&proposal_id));
                let db = db::open(&orch, clock.as_ref()).unwrap();
                let count: i64 = db
                    .connection()
                    .query_row(
                        "SELECT count(*) FROM pending_launches WHERE proposal_id=?1",
                        [proposal_id.to_string()],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(count, 0);
                assert!(
                    bot.continue_after_approval(proposal_id, &token)
                        .await
                        .unwrap_err()
                        .to_string()
                        .contains("pending launch is unavailable")
                );
            } else {
                // Reopen the authority and discard the in-memory continuation.
                bot.pending.clear();
                *bot.approval = ApprovalAuthority::new(
                    db::open(&orch, clock.as_ref()).unwrap(),
                    clock.as_ref(),
                    noko_redact::Redactor::new(),
                );
                let outcome = bot
                    .continue_after_approval(proposal_id, &token)
                    .await
                    .unwrap();
                assert!(matches!(
                    outcome,
                    SendOutcome::DroneDispatched {
                        output_ref: None,
                        ..
                    }
                ));
                if matches!(case, "worktree" | "spawn_failure") {
                    let _ = bot.supervisor.join_next().await;
                    let plans = launcher.plans.lock().unwrap();
                    let noko_orchestrator::caps::WorkspaceSnapshot::Worktree { path, .. } =
                        &plans[0].workspace
                    else {
                        panic!("expected isolated worktree")
                    };
                    assert!(path.is_dir());
                    assert!(path.starts_with(&worktree_dir));
                    assert_ne!(path, &inferred_repo);
                }
            }
        }
        _ => {
            let SendOutcome::DroneDispatched {
                drone_id,
                topic: selected_topic,
                placement,
                output_ref,
                ..
            } = result.unwrap()
            else {
                panic!("expected dispatch")
            };
            if case == "infer" {
                assert_eq!(selected_topic, TopicId::new("topic:repo").unwrap());
            }
            assert_eq!(
                placement,
                noko_orchestrator::launcher::PlacementDecision::Local
            );
            assert!(output_ref.is_none());
            assert!(store.get(drone_id).unwrap().is_some());
            if case == "followup" {
                let _ = bot.supervisor.join_next().await;
                let plans = launcher.plans.lock().unwrap();
                assert_eq!(plans[0].previous_outputs, vec![followup.unwrap().1]);
            }
            if case == "context" {
                let _ = bot.supervisor.join_next().await;
                let receipts = bot.collect_receipts().await.unwrap();
                assert_eq!(receipts.len(), 1);
                let partition = "topic-test".parse().unwrap();
                let memory = bot.memory.render_prompt(&partition).unwrap();
                let events = bot
                    .activity
                    .read(noko_bot::activity::ActivityQuery {
                        bot_id: bot.bot_id,
                        after_sequence: 0,
                        limit: Some(100),
                        wait_ms: 0,
                    })
                    .unwrap();
                let context = format!("{memory} {events:?}");
                assert!(context.contains(&drone_id.to_string()));
                assert!(!context.contains("SENTINEL_OUTPUT_BODY"));
            }
            if case == "hint" {
                assert!(turns.inputs.lock().unwrap().is_empty());
            }
        }
    }
}

#[tokio::test]
async fn question_routes_to_knowledge_handoff() {
    run_send_case("question").await;
}
#[tokio::test]
async fn task_dispatches_drone_local() {
    run_send_case("task").await;
}
#[tokio::test]
async fn workflow_hint_bypasses_router() {
    run_send_case("hint").await;
}
#[tokio::test]
async fn generated_mutating_requires_approval_then_runs_after_approve() {
    run_send_case("generated").await;
}
#[tokio::test]
async fn approval_drift_after_param_change_rejected() {
    run_send_case("drift").await;
}
#[tokio::test]
async fn pinned_ineligible_node_fails_closed() {
    run_send_case("pinned").await;
}

#[derive(Default)]
struct CaptureLauncher {
    plans: std::sync::Mutex<Vec<noko_orchestrator::caps::ResolvedLaunchPlan>>,
    output: Option<std::path::PathBuf>,
}
impl noko_orchestrator::launcher::DroneLauncher for CaptureLauncher {
    fn launch<'a>(
        &'a self,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        _sink: noko_orchestrator::launcher::DroneEventSink,
        _cancel: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            self.plans.lock().unwrap().push(plan.clone());
            match &self.output {
                Some(path) => Ok(noko_orchestrator::launcher::LaunchOutcome {
                    terminal: DroneTerminalStatus::Completed,
                    exit_code: Some(0),
                    steps_completed: 1,
                    artifacts: vec![],
                    output: noko_orchestrator::launcher::OutputPayload {
                        media_type: "text/plain".into(),
                        path: path.clone(),
                    },
                }),
                None => Err(noko_orchestrator::launcher::LaunchError(
                    "script ended".into(),
                )),
            }
        })
    }
    fn answer<'a>(
        &'a self,
        _drone: DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        _request_id: noko_orchestrator::ids::EscalationRequestId,
        _answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn followup_cross_topic_rejected() {
    run_send_case("cross_topic").await;
}
#[tokio::test]
async fn followup_outputs_passed_to_plan() {
    run_send_case("followup").await;
}

#[tokio::test]
async fn topic_inferred_from_cwd_git_root() {
    run_send_case("infer").await;
}
#[tokio::test]
async fn epoch_rotates_at_75_percent() {
    run_send_case("epoch").await;
}
#[tokio::test]
async fn main_context_contains_only_receipts() {
    run_send_case("context").await;
}

#[tokio::test]
async fn mutating_gitrepo_drone_uses_worktree() {
    run_send_case("worktree").await;
}

#[tokio::test]
async fn failed_spawn_removes_worktree_and_branch() {
    run_send_case("spawn_failure").await;
}
