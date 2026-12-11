use super::AutonomyCompletion;
use noko_tasks::{
    ClaimTaskRequest, CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskScheduling, TaskStore,
    TopicConfig, TopicId, TopicKind, TopicSandboxCeiling, WorkItemKind,
};
use std::sync::Arc;

#[test]
fn completion_producer_uses_payload_task_and_epoch_for_fencing() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let topic = TopicId::new("topic:completion").unwrap();
    let outbox = store.create_topic_outbox(topic.clone()).unwrap();
    store
        .create_topic(TopicConfig {
            id: topic.clone(),
            kind: TopicKind::General,
            memory_id: "topic-completion".into(),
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
                status: KanbanStatus::Todo,
            },
            &topic,
        )
        .unwrap();
    let task = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: Some(parent.id),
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
                conflict_zones: vec![],
                approved: true,
                max_attempts: 2,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    let claim = store
        .claim_next_task(ClaimTaskRequest {
            topic,
            drone_id: "worker".into(),
            primary_categories: vec!["code".into()],
            fallback_categories: vec![],
            current_slots: 1,
            integration_red: false,
            tasks_submitted: 0,
            retire_after_tasks: 2,
            tasks_completed: 0,
            max_tasks: 2,
            token_budget_exhausted: false,
            leased_until_ms: 100,
        })
        .unwrap()
        .unwrap();
    store
        .mark_dispatched(&task.id, "worker", claim.lease.attempt_epoch)
        .unwrap();
    let completion = AutonomyCompletion {
        task: task.id,
        drone: "worker".into(),
        epoch: claim.lease.attempt_epoch,
        head_sha: "head".into(),
        bundle: "bundle".into(),
    };
    let mut stale = completion.clone();
    stale.epoch += 1;
    assert!(stale.enqueue(&outbox).is_err());
    completion.enqueue(&outbox).unwrap();
    let mut delivered = Vec::new();
    let token = outbox
        .drain_fenced(100, |message| {
            delivered.push((message.task, message.epoch));
            Ok(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(delivered, [(task.id, claim.lease.attempt_epoch)]);
    drop(token);
}
