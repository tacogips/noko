use std::sync::Arc;

use noko_clock::SystemClock;
use noko_orchestrator::{
    discovery::{
        AuthoritativeDiscoverySnapshotProvider, DiscoveryError, DiscoveryPolicy,
        DiscoveryPolicyProvider, DiscoverySnapshotProvider,
    },
    merge_queue::{IntegrationLock, MergeError, MergeWorkspace, Preparation},
};
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemKind,
};

struct Workspace;
impl MergeWorkspace for Workspace {
    fn lock(&self, _: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError> {
        unreachable!()
    }
    fn tip(&self, _: &TopicId) -> Result<String, MergeError> {
        Ok("integration-tip".into())
    }
    fn prepare(&self, _: &TopicId, _: &str, _: &str) -> Result<Preparation, MergeError> {
        unreachable!()
    }
    fn is_ancestor(&self, _: &str, _: &str) -> Result<bool, MergeError> {
        unreachable!()
    }
    fn compare_and_swap(&self, _: &TopicId, _: &str, _: &str) -> Result<bool, MergeError> {
        unreachable!()
    }
}
struct Policy;
impl DiscoveryPolicyProvider for Policy {
    fn policy(&self, _: &TopicId) -> Result<DiscoveryPolicy, DiscoveryError> {
        Ok(DiscoveryPolicy {
            sla_breached: true,
            periodic_due: false,
            cooldown_elapsed: true,
        })
    }
}

#[tokio::test]
async fn snapshot_combines_task_store_integration_tip_and_policy() {
    let dir = tempfile::tempdir().unwrap();
    let tasks = Arc::new(
        SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap(),
    );
    let topic = TopicId::new("topic:fixture").unwrap();
    tasks
        .create_topic(TopicConfig {
            id: topic.clone(),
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
            &topic,
        )
        .unwrap();
    tasks
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "unscheduled".into(),
            parent: Some(parent.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let provider =
        AuthoritativeDiscoverySnapshotProvider::new(tasks, Arc::new(Workspace), Arc::new(Policy));
    let snapshot = provider.snapshot(&topic).await.unwrap();
    assert_eq!(snapshot.statuses, vec![KanbanStatus::Todo]);
    assert_eq!((snapshot.claimable, snapshot.active), (0, 0));
    assert!(!snapshot.integration_red);
    assert_eq!(snapshot.tip, "integration-tip");
    assert!(snapshot.sla_breached && !snapshot.periodic_due && snapshot.cooldown_elapsed);
}
