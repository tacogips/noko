#![cfg(any(target_os = "macos", target_os = "linux"))]

#[path = "../src/composition/serve/autonomy_synthetic.rs"]
mod serve_autonomy_support;
use noko::composition::autonomy::{
    AutonomyCompletion, AutonomyRuntime, AutonomyRuntimeInputs, AutonomySandboxInputs,
};
use noko_clock::SystemClock;
use noko_orchestrator::{
    discovery::{
        DiscoveryConfig, DiscoveryCoordinator, DiscoveryError, DiscoveryOutcome, DiscoveryPolicy,
        DiscoveryPolicyProvider, DiscoveryState,
    },
    host::BotHostLease,
    task_pool::AutonomousTaskScheduler,
};
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
use noko_tasks::{
    CreateWorkItem, KanbanStatus, ReviewVerdict, SqliteTaskStore, TaskScheduling, TaskStore,
    TopicConfig, TopicId, TopicKind, TopicSandboxCeiling, WorkItemKind,
};
use serve_autonomy_support::{SyntheticHost, git};
use std::{sync::Arc, time::Duration};

struct Policy;
impl DiscoveryPolicyProvider for Policy {
    fn policy(&self, _: &TopicId) -> Result<DiscoveryPolicy, DiscoveryError> {
        Ok(DiscoveryPolicy {
            sla_breached: false,
            periodic_due: true,
            cooldown_elapsed: true,
        })
    }
}

#[tokio::test]
#[cfg(target_os = "macos")]
async fn serve_autonomy_executes_reviews_merges_and_approves_discovery() {
    exercise_runtime(false, false, false, false, false, false).await;
}

#[tokio::test]
async fn startup_failure_never_yields_a_dispatch_handle() {
    exercise_runtime(true, false, false, false, false, false).await;
}

#[tokio::test]
async fn managed_runtime_dispatches_and_stops() {
    exercise_runtime(false, true, false, false, false, false).await;
}

#[tokio::test]
async fn runtime_uses_injected_shared_kill_switch() {
    exercise_runtime(false, false, true, false, false, false).await;
}

#[tokio::test]
async fn mismatched_budget_authorities_fail_before_recovery_or_dispatch() {
    exercise_runtime(false, false, false, true, false, false).await;
}

#[tokio::test]
async fn all_topics_recover_before_any_dispatch() {
    exercise_runtime(false, false, false, false, true, false).await;
}

#[tokio::test]
async fn completion_is_delivered_before_expired_attempt_is_reaped() {
    exercise_runtime(false, false, false, false, false, true).await;
}

async fn exercise_runtime(
    fail_startup: bool,
    managed: bool,
    check_shared: bool,
    mismatch: bool,
    fail_second_topic: bool,
    fenced_completion: bool,
) {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repo = root.join("repo");
    let scratch = root.join("scratch");
    let host_paths = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    for path in [
        &repo,
        &scratch,
        &host_paths.app_root,
        &host_paths.owner_home,
        &host_paths.state_dir,
    ] {
        std::fs::create_dir_all(path).unwrap();
    }
    git(&repo, &["init", "--quiet"]);
    std::fs::write(repo.join("base"), "base\n").unwrap();
    git(&repo, &["add", "base"]);
    git(&repo, &["commit", "--quiet", "-m", "base"]);
    git(&repo, &["branch", "noko/integration/demo"]);
    let topic = TopicId::new("topic:demo").unwrap();
    let mut store =
        SqliteTaskStore::open(&root.join("tasks.sqlite"), Arc::new(SystemClock)).unwrap();
    let outbox = Arc::new(
        store
            .create_topic_outbox::<AutonomyCompletion>(topic.clone())
            .unwrap(),
    );
    let store = Arc::new(store);
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-demo".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let parent = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Done,
            },
            &topic,
        )
        .unwrap();
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "execute".into(),
            parent: Some(parent.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &item.id,
            TaskScheduling {
                topic: topic.clone(),
                repo_id: "repo".into(),
                category: "code".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec!["synthetic".into()],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    #[cfg(target_os = "macos")]
    let developer = std::process::Command::new("/usr/bin/xcode-select")
        .arg("-p")
        .output()
        .unwrap();
    #[cfg(target_os = "macos")]
    assert!(developer.status.success());
    #[cfg(target_os = "macos")]
    let developer = std::path::PathBuf::from(String::from_utf8(developer.stdout).unwrap().trim());
    #[cfg(target_os = "macos")]
    let (backend, git_path, read_paths) = (
        SandboxBackend::Seatbelt,
        developer.join("usr/bin/git"),
        vec![developer],
    );
    #[cfg(target_os = "linux")]
    let (backend, git_path, read_paths) = (
        SandboxBackend::Bubblewrap,
        std::path::PathBuf::from("/usr/bin/git"),
        vec![],
    );
    let policy = SandboxPolicy {
        backend,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: repo.clone(),
        read_paths,
        write_paths: vec![repo.clone(), scratch.clone()],
        deny_write_paths: vec![],
        credential_paths: vec![],
        environment: [("PATH".into(), "/usr/bin:/bin".into())]
            .into_iter()
            .collect(),
    };
    let sandbox = AutonomySandboxInputs {
        git: git_path,
        test: "/bin/sh".into(),
        test_args: vec!["-c".into(), "true".into()],
        policy,
        host: host_paths,
        timeout: Duration::from_secs(10),
    };
    let host = Arc::new(SyntheticHost::new(repo.clone(), topic.clone()));
    let shared = Arc::new(DiscoveryState::open(&root.join("budget.sqlite"), 100).unwrap());
    let coordinator = BotHostLease::try_acquire(&root)
        .unwrap()
        .unwrap()
        .into_topic_coordinator()
        .unwrap();
    let make_inputs = |topic: TopicId| AutonomyRuntimeInputs {
        tasks: store.clone(),
        task_host: host.clone(),
        discovery_host: host.clone(),
        discovery_policy: Arc::new(Policy),
        host_coordinator: coordinator.clone(),
        topic,
        clock: Arc::new(SystemClock),
        repository: repo.clone(),
        scratch: scratch.clone(),
        sandbox: AutonomySandboxInputs {
            git: sandbox.git.clone(),
            test: sandbox.test.clone(),
            test_args: sandbox.test_args.clone(),
            policy: sandbox.policy.clone(),
            host: sandbox.host.clone(),
            timeout: sandbox.timeout,
        },
        budget_path: root.join("budget.sqlite"),
        session_token_budget: 100,
        dispatch_token_limit: 10,
        merge_token_limit: 10,
        lease_ttl_ms: 60000,
        discovery_config: DiscoveryConfig {
            parent: parent.id,
            repo_id: "repo".into(),
            category: "code".into(),
            drone_id: "discovery".into(),
            max_attempts: 2,
            max_merge_failures: 2,
            max_cycles: 2,
            cycle_token_limit: 10,
        },
        redactor: noko_redact::Redactor::new(),
    };
    let runtime =
        AutonomyRuntime::with_shared_state(make_inputs(topic.clone()), shared.clone()).unwrap();
    if fail_second_topic {
        let other_topic = TopicId::new("topic:other").unwrap();
        store
            .create_topic(TopicConfig {
                id: other_topic.clone(),
                kind: TopicKind::General,
                memory_id: "topic-other".into(),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: TopicSandboxCeiling::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        let other_repo = root.join("other-repo");
        std::fs::create_dir_all(&other_repo).unwrap();
        git(&other_repo, &["init", "--quiet"]);
        std::fs::write(other_repo.join("base"), "base\n").unwrap();
        git(&other_repo, &["add", "base"]);
        git(&other_repo, &["commit", "--quiet", "-m", "base"]);
        let mut other_inputs = make_inputs(other_topic.clone());
        other_inputs.repository = other_repo.clone();
        other_inputs.sandbox.policy.working_dir = other_repo.clone();
        other_inputs
            .sandbox
            .policy
            .write_paths
            .push(other_repo.clone());
        let other = AutonomyRuntime::with_shared_state(other_inputs, shared.clone()).unwrap();
        std::fs::rename(other_repo.join(".git"), other_repo.join("git-disabled")).unwrap();
        assert!(
            AutonomyRuntime::start_many_managed(
                vec![(runtime, topic.clone()), (other, other_topic)],
                Duration::from_millis(50),
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .is_err()
        );
        assert!(host.accepted.lock().unwrap().is_none());
        assert!(host.result.lock().unwrap().is_none());
        assert_eq!(
            store.get_item(&item.id).unwrap().unwrap().status,
            KanbanStatus::Todo
        );
        return;
    }
    if mismatch {
        let other_topic = TopicId::new("topic:other").unwrap();
        let other_state =
            Arc::new(DiscoveryState::open(&root.join("other-budget.sqlite"), 100).unwrap());
        let other =
            AutonomyRuntime::with_shared_state(make_inputs(other_topic.clone()), other_state)
                .unwrap();
        // If recovery starts, the missing Git directory causes a different error.
        std::fs::rename(repo.join(".git"), repo.join("git-disabled")).unwrap();
        let result = AutonomyRuntime::start_many_managed(
            vec![(runtime, topic.clone()), (other, other_topic)],
            Duration::from_millis(50),
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
        assert!(
            matches!(result, Err(ref error) if error == "autonomy runtimes must share one budget and kill switch")
        );
        assert!(host.accepted.lock().unwrap().is_none());
        assert_eq!(
            store.get_item(&item.id).unwrap().unwrap().status,
            KanbanStatus::Todo
        );
        return;
    }
    if fail_startup {
        // Break merge recovery after construction; startup must fail before the
        // scheduler can dispatch the ready task.
        std::fs::rename(repo.join(".git"), repo.join("git-disabled")).unwrap();
        assert!(
            AutonomyRuntime::start_many_managed(
                vec![(runtime, topic.clone())],
                Duration::from_millis(50),
                tokio_util::sync::CancellationToken::new(),
            )
            .await
            .is_err()
        );
        assert!(host.result.lock().unwrap().is_none());
        assert_eq!(
            store.get_item(&item.id).unwrap().unwrap().status,
            KanbanStatus::Todo
        );
        return;
    }
    if managed {
        AutonomyRuntime::run_managed(
            vec![(runtime, topic)],
            Duration::from_millis(50),
            tokio_util::sync::CancellationToken::new(),
            async {
                tokio::time::timeout(Duration::from_secs(10), async {
                    while host.accepted.lock().unwrap().is_none() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                })
                .await
                .unwrap();
                Ok(())
            },
        )
        .await
        .unwrap();
        return;
    }
    let runtime = runtime.startup(&topic).await.unwrap();
    if check_shared {
        shared.stop().unwrap();
        assert!(runtime.budget().stopped().unwrap());
        return;
    }
    let result = runtime.scheduler().on_queue_event(&topic).await.unwrap();
    assert!(result.errors.is_empty());
    assert_eq!(result.dispatched.len(), 1);
    let dispatched = &result.dispatched[0];
    assert_eq!(dispatched.claim.item.id, item.id);
    assert!(!repo.join("synthetic").exists());
    assert!(git(&repo, &["status", "--porcelain"]).is_empty());
    let epoch = dispatched.claim.lease.attempt_epoch;
    let (bundle, head) = host.result.lock().unwrap().clone().unwrap();
    if fenced_completion {
        // `tasks.sqlite` stays on the legacy SQLite engine until its own wave.
        let handle = noko_sqlitex::Database::open(
            &root.join("tasks.sqlite"),
            noko_sqlitex::OpenMode::ReadWriteExisting,
            &noko_sqlitex::SqliteOptions::writable_default(),
            tokio_util::sync::CancellationToken::new(),
        )
        .unwrap();
        let db = handle.connection();
        db.execute(
            "UPDATE autonomous_tasks SET leased_until=1 WHERE item_id=?1",
            [item.id.0.to_string()],
        )
        .unwrap();
        outbox
            .enqueue_fenced(
                &item.id,
                epoch,
                AutonomyCompletion {
                    task: item.id,
                    drone: dispatched.drone_id.to_string(),
                    epoch,
                    head_sha: head,
                    bundle,
                },
            )
            .unwrap();
        runtime
            .drain_and_reap(outbox.clone(), i64::MAX)
            .await
            .unwrap();
        assert_eq!(
            store.get_item(&item.id).unwrap().unwrap().status,
            KanbanStatus::PendingReview
        );
        assert!(
            outbox
                .enqueue_fenced(
                    &item.id,
                    epoch - 1,
                    AutonomyCompletion {
                        task: item.id,
                        drone: dispatched.drone_id.to_string(),
                        epoch: epoch - 1,
                        head_sha: "stale".into(),
                        bundle: "stale".into(),
                    }
                )
                .is_err()
        );
        return;
    }
    runtime
        .scheduler()
        .submit_for_review(&item.id, &dispatched.drone_id, epoch, &head, &bundle)
        .await
        .unwrap();
    store
        .claim_next_review(&topic, "reviewer", i64::MAX)
        .unwrap()
        .unwrap();
    store
        .record_review_outcome(
            &item.id,
            epoch,
            "reviewer",
            ReviewVerdict {
                passed: true,
                diff_within_zones: true,
                writes_workspace: false,
            },
        )
        .unwrap();
    let intent = runtime
        .merge()
        .prepare_bundle_merge_async(&topic, &item.id, epoch, &bundle)
        .await
        .unwrap()
        .unwrap();
    runtime.merge().commit_merge(&intent).unwrap();
    assert_eq!(
        store.get_item(&item.id).unwrap().unwrap().status,
        KanbanStatus::Done
    );
    assert_eq!(
        runtime.discovery().run_if_drained(&topic).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 1 }
    );
    let proposal = store
        .list_items(Some(KanbanStatus::Proposed))
        .unwrap()
        .remove(0);
    runtime
        .discovery()
        .approve_proposed(&proposal.id, vec!["src".into()], "digest")
        .unwrap();
    assert_eq!(
        store.get_item(&proposal.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    let handle = noko_sqlitex::Database::open(
        &root.join("tasks.sqlite"),
        noko_sqlitex::OpenMode::ReadWriteExisting,
        &noko_sqlitex::SqliteOptions::writable_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    let db = handle.connection();
    let approved: bool = db
        .query_row(
            "SELECT approved FROM autonomous_tasks WHERE item_id=?1",
            [proposal.id.0.to_string()],
            |row| row.get(0),
        )
        .unwrap();
    assert!(approved);
}
