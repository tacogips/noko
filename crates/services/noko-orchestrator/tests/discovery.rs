use noko_clock::SystemClock;
use noko_orchestrator::{
    discovery::{
        AutonomyBudget, CycleTokenAllowance, DiscoveryConfig, DiscoveryCoordinator, DiscoveryError,
        DiscoveryFinding, DiscoveryHost, DiscoveryOutcome, DiscoverySnapshot,
        DiscoverySnapshotProvider, DiscoveryState, DurableDiscoveryCoordinator, FailureClass,
    },
    launcher::BoxFuture,
};

#[test]
fn budget_authority_identity_requires_the_same_shared_state() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("budget.sqlite");
    let shared = Arc::new(DiscoveryState::open(&path, 100).unwrap());
    let first = AutonomyBudget::new(shared.clone());
    let second = AutonomyBudget::new(shared);
    let reopened = AutonomyBudget::new(Arc::new(DiscoveryState::open(&path, 100).unwrap()));
    assert!(first.shares_authority_with(&second));
    assert!(!first.shares_authority_with(&reopened));
}
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemKind,
};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

struct Host {
    snapshot: Mutex<DiscoverySnapshot>,
    calls: AtomicUsize,
    escalations: AtomicUsize,
}
impl DiscoverySnapshotProvider for Host {
    fn snapshot<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        Box::pin(async move { Ok(self.snapshot.lock().unwrap().clone()) })
    }
}
impl DiscoveryHost for Host {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        _: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Ok(vec![
                DiscoveryFinding {
                    test_id: "test-a".into(),
                    spec_ref: Some("spec-a".into()),
                    failure_class: FailureClass::TestFailure,
                    redacted_excerpt: "synthetic".into(),
                },
                DiscoveryFinding {
                    test_id: "test-a".into(),
                    spec_ref: Some("spec-a".into()),
                    failure_class: FailureClass::TestFailure,
                    redacted_excerpt: "different".into(),
                },
            ])
        })
    }
    fn stalled_backlog<'a>(&'a self, _: &'a TopicId) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        Box::pin(async move {
            self.escalations.fetch_add(1, Ordering::SeqCst);
            Ok(())
        })
    }
}

struct DropFlag(Arc<AtomicBool>);
impl Drop for DropFlag {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

struct BlockingHost {
    base: Arc<Host>,
    started: Arc<tokio::sync::Notify>,
    dropped: Arc<AtomicBool>,
}
impl DiscoverySnapshotProvider for BlockingHost {
    fn snapshot<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        self.base.snapshot(topic)
    }
}
impl DiscoveryHost for BlockingHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        _: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move {
            let _drop_flag = DropFlag(self.dropped.clone());
            self.started.notify_one();
            std::future::pending().await
        })
    }
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        self.base.stalled_backlog(topic)
    }
}

struct StopOnCompletionFuture {
    state: Arc<DiscoveryState>,
}
impl std::future::Future for StopOnCompletionFuture {
    type Output = Result<Vec<DiscoveryFinding>, DiscoveryError>;

    fn poll(
        self: std::pin::Pin<&mut Self>,
        _: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Self::Output> {
        std::task::Poll::Ready(Ok(vec![DiscoveryFinding {
            test_id: "test-a".into(),
            spec_ref: None,
            failure_class: FailureClass::TestFailure,
            redacted_excerpt: "synthetic".into(),
        }]))
    }
}
impl Drop for StopOnCompletionFuture {
    fn drop(&mut self) {
        self.state.stop().unwrap();
    }
}
struct StopOnCompletionHost {
    base: Arc<Host>,
    state: Arc<DiscoveryState>,
}
impl DiscoverySnapshotProvider for StopOnCompletionHost {
    fn snapshot<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        self.base.snapshot(topic)
    }
}
impl DiscoveryHost for StopOnCompletionHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        _: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(StopOnCompletionFuture {
            state: self.state.clone(),
        })
    }
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        self.base.stalled_backlog(topic)
    }
}

fn topic() -> TopicId {
    TopicId::new("topic:fixture").unwrap()
}
fn setup(
    dir: &std::path::Path,
    budget: u64,
) -> (DurableDiscoveryCoordinator, Arc<Host>, Arc<SqliteTaskStore>) {
    let tasks = Arc::new(
        SqliteTaskStore::open(
            &dir.canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap(),
    );
    tasks
        .create_topic(TopicConfig {
            id: topic(),
            kind: TopicKind::General,
            memory_id: "topic-fixture".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let parent = tasks
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Done,
            },
            &topic(),
        )
        .unwrap()
        .id;
    let host = Arc::new(Host {
        snapshot: Mutex::new(DiscoverySnapshot {
            statuses: vec![],
            claimable: 0,
            active: 0,
            sla_breached: false,
            integration_red: false,
            tip: "tip-a".into(),
            periodic_due: true,
            cooldown_elapsed: true,
        }),
        calls: AtomicUsize::new(0),
        escalations: AtomicUsize::new(0),
    });
    let coordinator = DurableDiscoveryCoordinator {
        state: Arc::new(DiscoveryState::open(&dir.join("budget.sqlite"), budget).unwrap()),
        tasks: tasks.clone(),
        host: host.clone(),
        snapshots: host.clone(),
        config: DiscoveryConfig {
            parent,
            repo_id: "repo".into(),
            category: "test".into(),
            drone_id: "drone".into(),
            max_attempts: 3,
            max_merge_failures: 2,
            max_cycles: 4,
            cycle_token_limit: 10,
        },
        redactor: noko_redact::Redactor::new(),
    };
    (coordinator, host, tasks)
}
#[tokio::test]
async fn discovery_deduplicates_and_persists_cycles() {
    let dir = tempfile::tempdir().unwrap();
    let (c, host, tasks) = setup(dir.path(), 100);
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 1 }
    );
    let proposed = tasks.list_items(Some(KanbanStatus::Proposed)).unwrap();
    assert_eq!(proposed.len(), 1);
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Skipped
    );
    host.snapshot.lock().unwrap().tip = "tip-b".into();
    assert_eq!(
        c.run_periodic_sweep(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 0 }
    );
    assert_eq!(
        DiscoveryState::open(&dir.path().join("budget.sqlite"), 999)
            .unwrap()
            .cycles_used(&topic())
            .unwrap(),
        2
    );
}
#[tokio::test]
async fn discovery_budget_exhaustion_stops() {
    let dir = tempfile::tempdir().unwrap();
    let (c, host, _) = setup(dir.path(), 10);
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 1 }
    );
    host.snapshot.lock().unwrap().tip = "tip-b".into();
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::BudgetExhausted
    );
    assert_eq!(host.calls.load(Ordering::SeqCst), 1);
    assert_eq!(c.state.cycles_used(&topic()).unwrap(), 1);
}
#[tokio::test]
async fn discovery_kill_switch_stops_before_host() {
    let dir = tempfile::tempdir().unwrap();
    let (c, host, _) = setup(dir.path(), 100);
    c.state.stop().unwrap();
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Stopped
    );
    assert_eq!(host.calls.load(Ordering::SeqCst), 0);
}
#[tokio::test]
async fn discovery_stalled_backlog_escalates() {
    let dir = tempfile::tempdir().unwrap();
    let (c, host, _) = setup(dir.path(), 100);
    host.snapshot
        .lock()
        .unwrap()
        .statuses
        .push(KanbanStatus::Todo);
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::StalledBacklog
    );
    assert_eq!(host.escalations.load(Ordering::SeqCst), 1);
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::StalledBacklog
    );
    assert_eq!(host.escalations.load(Ordering::SeqCst), 1);
    let db = rusqlite::Connection::open(dir.path().join("budget.sqlite")).unwrap();
    db.execute(
        "UPDATE discovery_escalations SET reserved_at=reserved_at-301",
        [],
    )
    .unwrap();
    assert_eq!(
        c.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::StalledBacklog
    );
    assert_eq!(host.escalations.load(Ordering::SeqCst), 2);
    assert_eq!(host.calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn discovery_kill_switch_cancels_running_drone() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, tasks) = setup(dir.path(), 100);
    let started = Arc::new(tokio::sync::Notify::new());
    let dropped = Arc::new(AtomicBool::new(false));
    coordinator.host = Arc::new(BlockingHost {
        base: host,
        started: started.clone(),
        dropped: dropped.clone(),
    });
    let other_state = DiscoveryState::open(&dir.path().join("budget.sqlite"), 100).unwrap();
    let run = tokio::spawn(async move { coordinator.run_if_drained(&topic()).await });
    tokio::time::timeout(std::time::Duration::from_secs(1), started.notified())
        .await
        .unwrap();
    other_state.stop().unwrap();
    let outcome = tokio::time::timeout(std::time::Duration::from_secs(1), run)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(outcome, DiscoveryOutcome::Stopped);
    assert!(
        tasks
            .list_items(Some(KanbanStatus::Proposed))
            .unwrap()
            .is_empty()
    );
    assert!(dropped.load(Ordering::SeqCst));
}

#[tokio::test]
async fn discovery_kill_switch_after_drone_before_filing() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, tasks) = setup(dir.path(), 100);
    coordinator.host = Arc::new(StopOnCompletionHost {
        base: host,
        state: Arc::new(DiscoveryState::open(&dir.path().join("budget.sqlite"), 100).unwrap()),
    });
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Stopped
    );
    assert!(
        tasks
            .list_items(Some(KanbanStatus::Proposed))
            .unwrap()
            .is_empty()
    );
}

#[tokio::test]
async fn discovery_sla_breach_escalates_without_backlog() {
    let dir = tempfile::tempdir().unwrap();
    let (coordinator, host, _) = setup(dir.path(), 100);
    host.snapshot.lock().unwrap().sla_breached = true;
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::StalledBacklog
    );
    assert_eq!(host.escalations.load(Ordering::SeqCst), 1);
    assert_eq!(host.calls.load(Ordering::SeqCst), 0);
}

struct FindingsHost {
    base: Arc<Host>,
    findings: Result<Vec<DiscoveryFinding>, String>,
}
impl DiscoverySnapshotProvider for FindingsHost {
    fn snapshot<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        self.base.snapshot(topic)
    }
}
impl DiscoveryHost for FindingsHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        _: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move { self.findings.clone().map_err(DiscoveryError::Host) })
    }
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        self.base.stalled_backlog(topic)
    }
}

#[tokio::test]
async fn invalid_batch_does_not_file_earlier_findings() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, tasks) = setup(dir.path(), 100);
    let finding = DiscoveryFinding {
        test_id: "valid".into(),
        spec_ref: None,
        failure_class: FailureClass::TestFailure,
        redacted_excerpt: "evidence".into(),
    };
    let mut invalid = finding.clone();
    invalid.test_id.clear();
    coordinator.host = Arc::new(FindingsHost {
        base: host,
        findings: Ok(vec![finding, invalid]),
    });
    assert!(matches!(
        coordinator.run_if_drained(&topic()).await,
        Err(DiscoveryError::Invalid(_))
    ));
    assert!(
        tasks
            .list_items(Some(KanbanStatus::Proposed))
            .unwrap()
            .is_empty()
    );
}

#[tokio::test]
async fn host_error_consumes_reserved_cycle() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, _) = setup(dir.path(), 100);
    coordinator.host = Arc::new(FindingsHost {
        base: host,
        findings: Err("synthetic failure".into()),
    });
    assert!(matches!(
        coordinator.run_if_drained(&topic()).await,
        Err(DiscoveryError::Host(_))
    ));
    assert_eq!(coordinator.state.cycles_used(&topic()).unwrap(), 1);
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Skipped
    );
}

#[tokio::test]
async fn redacts_finding_identity_before_persisting_fingerprint_and_excerpt() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, tasks) = setup(dir.path(), 100);
    coordinator
        .redactor
        .register_secret("synthetic-sensitive-value");
    coordinator.host = Arc::new(FindingsHost {
        base: host,
        findings: Ok(vec![DiscoveryFinding {
            test_id: "test-synthetic-sensitive-value".into(),
            spec_ref: Some("spec-synthetic-sensitive-value".into()),
            failure_class: FailureClass::TestFailure,
            redacted_excerpt: "evidence synthetic-sensitive-value".into(),
        }]),
    });
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 1 }
    );
    let proposed = tasks.list_items(Some(KanbanStatus::Proposed)).unwrap();
    assert_eq!(proposed.len(), 1);
    assert!(!proposed[0].title.contains("synthetic-sensitive-value"));
    let db = rusqlite::Connection::open(dir.path().join("tasks.sqlite")).unwrap();
    let (fingerprint, excerpt, approved, origin): (String, String, i64, String) = db.query_row(
        "SELECT fingerprint, discovery_excerpt, approved, origin FROM autonomous_tasks WHERE item_id=?1",
        [proposed[0].id.0.to_string()],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
    ).unwrap();
    assert!(!fingerprint.contains("synthetic-sensitive-value"));
    assert!(fingerprint.contains("test-[REDACTED]"));
    assert!(fingerprint.contains("spec-[REDACTED]"));
    assert_eq!(excerpt, "evidence [REDACTED]");
    assert_eq!(approved, 0);
    assert!(origin.contains("Discovery"));
}

#[tokio::test]
async fn finding_fingerprint_variants_and_terminal_status_deduplication() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, tasks) = setup(dir.path(), 100);
    let base = DiscoveryFinding {
        test_id: "test-a".into(),
        spec_ref: Some("spec-a".into()),
        failure_class: FailureClass::TestFailure,
        redacted_excerpt: "evidence".into(),
    };
    let mut by_test = base.clone();
    by_test.test_id = "test-b".into();
    let mut by_spec = base.clone();
    by_spec.spec_ref = Some("spec-b".into());
    let mut by_class = base.clone();
    by_class.failure_class = FailureClass::Regression;
    coordinator.host = Arc::new(FindingsHost {
        base: host.clone(),
        findings: Ok(vec![base, by_test, by_spec, by_class]),
    });
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 4 }
    );
    let proposed = tasks.list_items(Some(KanbanStatus::Proposed)).unwrap();
    assert_eq!(proposed.len(), 4);
    let db = rusqlite::Connection::open(dir.path().join("tasks.sqlite")).unwrap();
    for (item, status) in proposed.iter().take(2).zip(["\"Done\"", "\"Cancelled\""]) {
        db.execute(
            "UPDATE work_items SET status=?1 WHERE id=?2",
            rusqlite::params![status, item.id.0.to_string()],
        )
        .unwrap();
    }
    host.snapshot.lock().unwrap().tip = "tip-b".into();
    assert_eq!(
        coordinator.run_periodic_sweep(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 0 }
    );
    assert_eq!(tasks.list_items(Some(KanbanStatus::Done)).unwrap().len(), 2); // parent plus completed finding
    assert_eq!(
        tasks
            .list_items(Some(KanbanStatus::Cancelled))
            .unwrap()
            .len(),
        1
    );
}

#[tokio::test]
async fn approval_and_shared_budget_are_exposed() {
    let dir = tempfile::tempdir().unwrap();
    let (coordinator, _, tasks) = setup(dir.path(), 100);
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 1 }
    );
    let item = tasks
        .list_items(Some(KanbanStatus::Proposed))
        .unwrap()
        .remove(0);
    coordinator
        .approve_proposed(&item.id, vec!["src".into()], "digest")
        .unwrap();
    assert!(
        tasks
            .list_items(Some(KanbanStatus::Proposed))
            .unwrap()
            .is_empty()
    );
    let a = coordinator.autonomy_budget();
    let b = a.clone();
    assert!(a.reserve_tokens(90).unwrap());
    assert!(!b.reserve_tokens(1).unwrap());
    b.stop().unwrap();
    assert!(a.stopped().unwrap());
}

struct BudgetHost {
    base: Arc<Host>,
}
impl DiscoveryHost for BudgetHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        allowance: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async move {
            assert_eq!(allowance.limit(), 10);
            assert!(allowance.try_consume(7));
            assert!(!allowance.try_consume(4));
            assert!(allowance.try_consume(3));
            Ok(vec![])
        })
    }
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        self.base.stalled_backlog(topic)
    }
}
#[tokio::test]
async fn host_token_allowance_enforces_cycle_limit() {
    let dir = tempfile::tempdir().unwrap();
    let (mut coordinator, host, _) = setup(dir.path(), 100);
    coordinator.host = Arc::new(BudgetHost { base: host });
    assert_eq!(
        coordinator.run_if_drained(&topic()).await.unwrap(),
        DiscoveryOutcome::Completed { filed: 0 }
    );
}

#[tokio::test]
async fn resolved_policy_uses_durable_cycle_timing() {
    use noko_orchestrator::discovery::{DiscoveryPolicyProvider, ResolvedPoolDiscoveryPolicy};
    use noko_workflow::model::{AutonomousPoolConfig, resolve_autonomous_pool};

    let dir = tempfile::tempdir().unwrap();
    let (coordinator, _, tasks) = setup(dir.path(), 100);
    let host = AutonomousPoolConfig {
        enabled: Some(true),
        ..Default::default()
    };
    let topic_pool = AutonomousPoolConfig {
        discovery_cadence_minutes: Some(60),
        ..Default::default()
    };
    let pool = resolve_autonomous_pool(Some(&host), Some(&topic_pool), None).unwrap();
    let state_path = dir.path().join("budget.sqlite");
    let policy = ResolvedPoolDiscoveryPolicy::new(
        topic(),
        pool.clone(),
        tasks.clone(),
        coordinator.state.clone(),
        Arc::new(SystemClock),
    );
    assert!(policy.policy(&topic()).unwrap().periodic_due);
    coordinator.run_if_drained(&topic()).await.unwrap();
    let reopened = Arc::new(DiscoveryState::open(&state_path, 100).unwrap());
    assert!(reopened.last_cycle_at(&topic()).unwrap().is_some());
    let policy = ResolvedPoolDiscoveryPolicy::new(
        topic(),
        pool,
        tasks.clone(),
        reopened,
        Arc::new(SystemClock),
    );
    let actual = policy.policy(&topic()).unwrap();
    assert!(!actual.periodic_due);
    assert!(!actual.sla_breached);
    // Unrelated edits must not reset the review-entry timestamp.
    let db = rusqlite::Connection::open(dir.path().join("tasks.sqlite")).unwrap();
    db.execute(
        "UPDATE work_items SET status='\"PendingReview\"' WHERE status='\"Proposed\"'",
        [],
    )
    .unwrap();
    db.execute(
        "UPDATE work_items SET updated_at='2999-01-01T00:00:00Z' WHERE status='\"PendingReview\"'",
        [],
    )
    .unwrap();
    use noko_clock::Clock;
    let clock = Arc::new(noko_clock::FakeClock::new(SystemClock.now()));
    clock.advance(std::time::Duration::from_secs(31 * 60));
    let delayed = ResolvedPoolDiscoveryPolicy::new(
        topic(),
        resolve_autonomous_pool(Some(&host), Some(&topic_pool), None).unwrap(),
        tasks,
        coordinator.state.clone(),
        clock,
    );
    assert!(delayed.policy(&topic()).unwrap().sla_breached);
    assert!(
        policy
            .policy(&TopicId::new("topic:other").unwrap())
            .is_err()
    );
}
