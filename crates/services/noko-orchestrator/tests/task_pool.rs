#[path = "support/autonomy.rs"]
mod autonomy;
#[allow(dead_code)]
#[path = "support/bundle.rs"]
mod bundle;
use noko_clock::{Clock, FakeClock, SystemClock};
use noko_orchestrator::{
    host::BotHostLease,
    ids::DroneId,
    launcher::BoxFuture,
    task_pool::{
        AutonomousTaskScheduler, DroneScopePolicy, IdleDrone, PullTaskScheduler, SchedulerError,
        TaskDroneHost,
    },
};
use noko_tasks::{
    ClaimedWorkItem, CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskScheduling, TaskStore,
    TopicConfig, TopicId, TopicKind, TopicOutbox, TopicSandboxCeiling, WorkItemKind,
};
use std::sync::{Arc, Mutex};
use std::time::Duration;

struct Host(Mutex<Vec<IdleDrone>>);
impl TaskDroneHost for Host {
    fn integration_base(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Ok(bundle::fixture().0.parent().unwrap().to_path_buf())
    }
    fn bundle_quarantine_root(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Ok(std::env::temp_dir())
    }
    fn validate_review_bundle<'a>(
        &'a self,
        bundle: &'a std::path::Path,
        _: &'a str,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            if bundle == std::path::Path::new("invalid") {
                Err(SchedulerError::Host("invalid bundle".into()))
            } else {
                Ok(())
            }
        })
    }
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async move { Ok(self.0.lock().unwrap().clone()) })
    }
    fn dispatch<'a>(
        &'a self,
        drone: DroneId,
        _: &'a ClaimedWorkItem,
        token_limit: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            assert_eq!(token_limit, 1);
            self.0
                .lock()
                .unwrap()
                .retain(|d| d.policy.drone_id != drone);
            Ok(())
        })
    }
}
fn worker(topic: &TopicId) -> IdleDrone {
    IdleDrone {
        policy: DroneScopePolicy {
            drone_id: DroneId::try_from(uuid::Uuid::now_v7()).unwrap(),
            topic: topic.clone(),
            primary_categories: vec!["code".into()],
            fallback_categories: vec![],
            tasks_submitted: 0,
            retire_after_tasks: 5,
            max_tasks: 5,
            token_budget_exhausted: false,
        },
        tasks_completed: 0,
        current_slots: 2,
        integration_red: false,
    }
}
#[tokio::test]
async fn pulls_respect_zones_and_expiry_reclaims_with_epoch_fence() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let topic = TopicId::new("topic:pool-test").unwrap();
    let outbox = TopicOutbox::<()>::for_test(topic.clone());
    let mut store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        clock.clone(),
    )
    .unwrap();
    store.bind_outbox(&outbox).unwrap();
    let store = Arc::new(store);
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-pool-test".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let root = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let make = |title: &str, zone: &str| {
        let item = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Task,
                title: title.into(),
                parent: Some(root.id),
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
                    conflict_zones: vec![zone.into()],
                    approved: true,
                    max_attempts: 2,
                    max_merge_failures: 2,
                },
            )
            .unwrap();
        item
    };
    let first_item = make("first", "src");
    let second_item = make("second", "src/nested");
    let first_worker = worker(&topic);
    let second_worker = worker(&topic);
    let host = Arc::new(Host(Mutex::new(vec![
        first_worker.clone(),
        second_worker.clone(),
    ])));
    let scheduler = PullTaskScheduler::new(
        store.clone(),
        host.clone(),
        clock.clone(),
        1000,
        BotHostLease::try_acquire(&dir.path().canonicalize().unwrap())
            .unwrap()
            .unwrap()
            .take_dispatch_lease()
            .unwrap(),
        test_budget(),
        1,
    )
    .unwrap();
    let dispatched = scheduler.on_queue_event(&topic).await.unwrap().dispatched;
    assert_eq!(dispatched.len(), 1);
    assert_eq!(host.0.lock().unwrap().len(), 1);
    let first = &dispatched[0];
    let independent = make("independent", "docs");
    let other = scheduler.on_queue_event(&topic).await.unwrap();
    assert_eq!(other.dispatched.len(), 1);
    assert_eq!(other.dispatched[0].drone_id, second_worker.policy.drone_id);
    assert_eq!(other.dispatched[0].claim.item.id, independent.id);
    let overlapping = if first.claim.item.id == first_item.id {
        &second_item
    } else {
        &first_item
    };
    assert_eq!(
        store.get_item(&overlapping.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    assert!(
        scheduler
            .submit_for_review(
                &independent.id,
                &other.dispatched[0].drone_id,
                other.dispatched[0].claim.lease.attempt_epoch,
                "independent-head",
                std::path::Path::new("invalid"),
            )
            .await
            .is_err()
    );
    assert_eq!(
        store.get_item(&independent.id).unwrap().unwrap().status,
        KanbanStatus::InProgress
    );
    scheduler
        .submit_for_review(
            &independent.id,
            &other.dispatched[0].drone_id,
            other.dispatched[0].claim.lease.attempt_epoch,
            bundle::fixture().1,
            bundle::fixture().0,
        )
        .await
        .unwrap();
    host.0.lock().unwrap().push(second_worker);
    clock.advance(Duration::from_millis(500));
    scheduler
        .renew_lease_on_heartbeat(
            &first.claim.item.id,
            &first.drone_id,
            first.claim.lease.attempt_epoch,
        )
        .await
        .unwrap();
    clock.advance(Duration::from_millis(500));
    assert_eq!(
        scheduler
            .reap_expired(&topic, outbox.drain(|_| Ok::<_, ()>(())).unwrap().unwrap())
            .await
            .unwrap(),
        0
    );
    clock.advance(Duration::from_millis(500));
    assert_eq!(
        scheduler
            .reap_expired(&topic, outbox.drain(|_| Ok::<_, ()>(())).unwrap().unwrap())
            .await
            .unwrap(),
        1
    );
    let next = scheduler.on_queue_event(&topic).await.unwrap().dispatched;
    assert_eq!(next.len(), 1);
    assert_eq!(next[0].claim.item.id, first.claim.item.id);
    assert!(next[0].claim.lease.attempt_epoch > first.claim.lease.attempt_epoch);
    assert!(
        scheduler
            .submit_for_review(
                &first.claim.item.id,
                &first.drone_id,
                first.claim.lease.attempt_epoch,
                "stale",
                std::path::Path::new("bundle")
            )
            .await
            .is_err()
    );
    assert!(
        scheduler
            .renew_lease_on_heartbeat(
                &first.claim.item.id,
                &first.drone_id,
                first.claim.lease.attempt_epoch
            )
            .await
            .is_err()
    );
    scheduler
        .submit_for_review(
            &next[0].claim.item.id,
            &next[0].drone_id,
            next[0].claim.lease.attempt_epoch,
            bundle::fixture().1,
            bundle::fixture().0,
        )
        .await
        .unwrap();
    assert_eq!(
        store
            .get_item(&next[0].claim.item.id)
            .unwrap()
            .unwrap()
            .status,
        KanbanStatus::PendingReview
    );
}

struct FailingHost {
    idle: Mutex<Vec<IdleDrone>>,
    failed: Mutex<Option<(DroneId, u64)>>,
}
impl TaskDroneHost for FailingHost {
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async move { Ok(self.idle.lock().unwrap().clone()) })
    }
    fn dispatch<'a>(
        &'a self,
        drone: DroneId,
        claim: &'a ClaimedWorkItem,
        _: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            let mut failed = self.failed.lock().unwrap();
            if failed.is_none() {
                *failed = Some((drone, claim.lease.attempt_epoch));
                return Err(SchedulerError::Rejected("synthetic failure".into()));
            }
            self.idle
                .lock()
                .unwrap()
                .retain(|d| d.policy.drone_id != drone);
            Ok(())
        })
    }
}

#[tokio::test]
async fn dispatch_failure_releases_claim_and_serves_other_workers() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let topic = TopicId::new("topic:failure-test").unwrap();
    let outbox = TopicOutbox::<()>::for_test(topic.clone());
    let mut store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        clock.clone(),
    )
    .unwrap();
    store.bind_outbox(&outbox).unwrap();
    let store = Arc::new(store);
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-failure-test".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let root = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let make = |title: &str, category: &str| {
        let item = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Task,
                title: title.into(),
                parent: Some(root.id),
                status: KanbanStatus::Todo,
            })
            .unwrap();
        store
            .configure_task(
                &item.id,
                TaskScheduling {
                    topic: topic.clone(),
                    repo_id: "repo".into(),
                    category: category.into(),
                    priority: 1,
                    depends_on: vec![],
                    conflict_zones: vec![category.into()],
                    approved: true,
                    max_attempts: 1,
                    max_merge_failures: 1,
                },
            )
            .unwrap();
        item
    };
    let failed_item = make("failed", "code");
    let other_item = make("other", "docs");
    let first = worker(&topic);
    let mut second = worker(&topic);
    second.policy.primary_categories = vec!["docs".into()];
    let host = Arc::new(FailingHost {
        idle: Mutex::new(vec![first.clone(), second.clone()]),
        failed: Mutex::new(None),
    });
    let scheduler = PullTaskScheduler::new(
        store.clone(),
        host.clone(),
        clock.clone(),
        1000,
        BotHostLease::try_acquire(&dir.path().canonicalize().unwrap())
            .unwrap()
            .unwrap()
            .take_dispatch_lease()
            .unwrap(),
        test_budget(),
        1,
    )
    .unwrap();
    let result = scheduler.on_queue_event(&topic).await.unwrap();
    assert_eq!(result.errors.len(), 1);
    assert!(
        matches!(&result.errors[0].error, SchedulerError::Rejected(message) if message == "synthetic failure")
    );
    assert!(result.errors[0].release_error.is_none());
    assert_eq!(result.dispatched.len(), 1);
    assert_eq!(result.dispatched[0].drone_id, second.policy.drone_id);
    assert_eq!(result.dispatched[0].claim.item.id, other_item.id);
    assert_eq!(
        store.get_item(&failed_item.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    let failed_epoch = host.failed.lock().unwrap().unwrap().1;
    let retry = scheduler.on_queue_event(&topic).await.unwrap();
    assert!(retry.errors.is_empty());
    assert_eq!(retry.dispatched.len(), 1);
    assert_eq!(retry.dispatched[0].claim.item.id, failed_item.id);
    assert!(retry.dispatched[0].claim.lease.attempt_epoch > failed_epoch);
    // The one-attempt cap permits this retry only if the rejected dispatch did not consume an attempt.
    clock.advance(Duration::from_millis(1000));
    assert_eq!(
        scheduler
            .reap_expired(&topic, outbox.drain(|_| Ok::<_, ()>(())).unwrap().unwrap())
            .await
            .unwrap(),
        2
    );
    assert_eq!(
        store.get_item(&failed_item.id).unwrap().unwrap().status,
        KanbanStatus::Blocked
    );
    host.idle.lock().unwrap().push(first);
    assert!(
        scheduler
            .on_queue_event(&topic)
            .await
            .unwrap()
            .dispatched
            .is_empty()
    );
}

struct SlowHost {
    idle: IdleDrone,
    accepted: tokio::sync::Notify,
    resume: tokio::sync::Notify,
    claim: Mutex<Option<ClaimedWorkItem>>,
}

impl TaskDroneHost for SlowHost {
    fn integration_base(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Ok(bundle::fixture().0.parent().unwrap().to_path_buf())
    }
    fn bundle_quarantine_root(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Ok(std::env::temp_dir())
    }
    fn validate_review_bundle<'a>(
        &'a self,
        _: &'a std::path::Path,
        _: &'a str,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async { Ok(()) })
    }
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async move { Ok(vec![self.idle.clone()]) })
    }

    fn dispatch<'a>(
        &'a self,
        _: DroneId,
        claim: &'a ClaimedWorkItem,
        _: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            *self.claim.lock().unwrap() = Some(claim.clone());
            self.accepted.notify_one();
            self.resume.notified().await;
            Ok(())
        })
    }
}

#[tokio::test]
async fn slow_dispatch_does_not_block_heartbeat_or_submission() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let store = Arc::new(
        SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            clock.clone(),
        )
        .unwrap(),
    );
    let topic = TopicId::new("topic:slow-dispatch").unwrap();
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-slow-dispatch".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let root = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: Some(root.id),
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
                conflict_zones: vec![],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    let host = Arc::new(SlowHost {
        idle: worker(&topic),
        accepted: tokio::sync::Notify::new(),
        resume: tokio::sync::Notify::new(),
        claim: Mutex::new(None),
    });
    let scheduler = Arc::new(
        PullTaskScheduler::new(
            store,
            host.clone(),
            clock,
            1000,
            BotHostLease::try_acquire(&dir.path().canonicalize().unwrap())
                .unwrap()
                .unwrap()
                .take_dispatch_lease()
                .unwrap(),
            test_budget(),
            1,
        )
        .unwrap(),
    );
    let run = {
        let scheduler = scheduler.clone();
        let topic = topic.clone();
        tokio::spawn(async move { scheduler.on_queue_event(&topic).await })
    };
    host.accepted.notified().await;
    let claim = host.claim.lock().unwrap().clone().unwrap();
    let drone = host.idle.policy.drone_id;
    tokio::time::timeout(Duration::from_secs(10), async {
        scheduler
            .renew_lease_on_heartbeat(&item.id, &drone, claim.lease.attempt_epoch)
            .await
            .unwrap();
        scheduler
            .submit_for_review(
                &item.id,
                &drone,
                claim.lease.attempt_epoch,
                bundle::fixture().1,
                bundle::fixture().0,
            )
            .await
            .unwrap();
    })
    .await
    .expect("heartbeat and submission must not wait for dispatch");
    host.resume.notify_one();
    run.await.unwrap().unwrap();
}

struct RecoveryHost {
    accepted: bool,
}
impl TaskDroneHost for RecoveryHost {
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async { Ok(vec![]) })
    }
    fn accepted<'a>(
        &'a self,
        _: DroneId,
        _: &'a noko_tasks::WorkItemId,
        _: u64,
    ) -> BoxFuture<'a, Result<bool, SchedulerError>> {
        Box::pin(async move { Ok(self.accepted) })
    }
    fn dispatch<'a>(
        &'a self,
        _: DroneId,
        _: &'a ClaimedWorkItem,
        _: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async { panic!("reconciliation must not redispatch") })
    }
}

#[tokio::test]
async fn restart_reconciles_accepted_and_unaccepted_intents() {
    for accepted in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
        let clock = Arc::new(FakeClock::new(SystemClock.now()));
        let store = Arc::new(SqliteTaskStore::open(&path, clock.clone()).unwrap());
        let topic = TopicId::new("topic:recovery-test").unwrap();
        store
            .create_topic(TopicConfig {
                id: topic.clone(),
                kind: TopicKind::General,
                memory_id: "topic-recovery-test".into(),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: TopicSandboxCeiling::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        let root = store
            .create_topic_item(
                CreateWorkItem {
                    kind: WorkItemKind::Topic,
                    title: "topic".into(),
                    parent: None,
                    status: KanbanStatus::Todo,
                },
                &topic,
            )
            .unwrap();
        let item = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Task,
                title: "task".into(),
                parent: Some(root.id),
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
                    conflict_zones: vec![],
                    approved: true,
                    max_attempts: 2,
                    max_merge_failures: 2,
                },
            )
            .unwrap();
        let drone = worker(&topic).policy.drone_id;
        let claim = store
            .claim_next_task(noko_tasks::ClaimTaskRequest {
                topic: topic.clone(),
                drone_id: drone.to_string(),
                primary_categories: vec!["code".into()],
                fallback_categories: vec![],
                current_slots: 1,
                integration_red: false,
                tasks_submitted: 0,
                retire_after_tasks: 5,
                tasks_completed: 0,
                max_tasks: 5,
                token_budget_exhausted: false,
                leased_until_ms: clock.now().timestamp_millis() + 1000,
            })
            .unwrap()
            .unwrap();
        drop(store);
        let reopened = Arc::new(SqliteTaskStore::open(&path, clock.clone()).unwrap());
        let scheduler = PullTaskScheduler::new(
            reopened.clone(),
            Arc::new(RecoveryHost { accepted }),
            clock,
            1000,
            BotHostLease::try_acquire(&dir.path().canonicalize().unwrap())
                .unwrap()
                .unwrap()
                .take_dispatch_lease()
                .unwrap(),
            test_budget(),
            1,
        )
        .unwrap();
        scheduler
            .reconcile_dispatch_on_startup(&topic)
            .await
            .unwrap();
        scheduler
            .reconcile_dispatch_on_startup(&topic)
            .await
            .unwrap();
        assert!(
            reopened
                .pending_dispatch_intents(&topic)
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            reopened.get_item(&claim.item.id).unwrap().unwrap().status,
            if accepted {
                KanbanStatus::InProgress
            } else {
                KanbanStatus::Todo
            }
        );
        if accepted {
            assert!(
                reopened
                    .release_claim(&item.id, &drone.to_string(), claim.lease.attempt_epoch)
                    .is_err()
            );
        }
    }
}

#[tokio::test]
async fn stopped_shared_budget_prevents_dispatch() {
    let dir = tempfile::tempdir().unwrap();
    let root_path = dir.path().canonicalize().unwrap();
    let clock = Arc::new(SystemClock);
    let store =
        Arc::new(SqliteTaskStore::open(&root_path.join("tasks.sqlite"), clock.clone()).unwrap());
    let topic = TopicId::new("topic:stopped").unwrap();
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-stopped".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let root = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let task = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: Some(root.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &task.id,
            TaskScheduling {
                topic: topic.clone(),
                repo_id: "repo".into(),
                category: "code".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec!["src".into()],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    let coordinator =
        autonomy::coordinator(&root_path.join("budget.sqlite"), store.clone(), root.id);
    let host = Arc::new(Host(Mutex::new(vec![worker(&topic)])));
    let scheduler = PullTaskScheduler::new(
        store.clone(),
        host.clone(),
        clock,
        1000,
        BotHostLease::try_acquire(&root_path)
            .unwrap()
            .unwrap()
            .take_dispatch_lease()
            .unwrap(),
        coordinator.autonomy_budget(),
        1,
    )
    .unwrap();
    coordinator.autonomy_budget().stop().unwrap();
    let outcome = scheduler.on_queue_event(&topic).await.unwrap();
    assert!(outcome.dispatched.is_empty());
    assert!(outcome.errors.is_empty());
    assert_eq!(host.0.lock().unwrap().len(), 1);
    assert_eq!(
        store.get_item(&task.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
}

#[tokio::test]
async fn reservation_error_releases_unaccepted_claim() {
    let dir = tempfile::tempdir().unwrap();
    let root_path = dir.path().canonicalize().unwrap();
    let clock = Arc::new(SystemClock);
    let store =
        Arc::new(SqliteTaskStore::open(&root_path.join("tasks.sqlite"), clock.clone()).unwrap());
    let topic = TopicId::new("topic:reservation-error").unwrap();
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-reservation-error".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let root = store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let task = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: Some(root.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &task.id,
            TaskScheduling {
                topic: topic.clone(),
                repo_id: "repo".into(),
                category: "code".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec!["src".into()],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    let coordinator =
        autonomy::coordinator(&root_path.join("budget.sqlite"), store.clone(), root.id);
    let host = Arc::new(Host(Mutex::new(vec![worker(&topic)])));
    let scheduler = PullTaskScheduler::new(
        store.clone(),
        host.clone(),
        clock,
        1000,
        BotHostLease::try_acquire(&root_path)
            .unwrap()
            .unwrap()
            .take_dispatch_lease()
            .unwrap(),
        coordinator.autonomy_budget(),
        u64::MAX,
    )
    .unwrap();
    let outcome = scheduler.on_queue_event(&topic).await.unwrap();
    assert!(outcome.dispatched.is_empty());
    assert_eq!(outcome.errors.len(), 1);
    assert!(
        outcome.errors[0]
            .error
            .to_string()
            .contains("token reservation overflow")
    );
    assert!(outcome.errors[0].release_error.is_none());
    assert!(store.pending_dispatch_intents(&topic).unwrap().is_empty());
    assert_eq!(host.0.lock().unwrap().len(), 1);
    assert_eq!(
        store.get_item(&task.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
}

fn test_budget() -> noko_orchestrator::discovery::AutonomyBudget {
    let state = noko_orchestrator::discovery::DiscoveryState::open(
        std::path::Path::new(":memory:"),
        1_000_000,
    )
    .unwrap();
    noko_orchestrator::discovery::AutonomyBudget::new(std::sync::Arc::new(state))
}
