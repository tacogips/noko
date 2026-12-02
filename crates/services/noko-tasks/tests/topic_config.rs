use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemKind,
};
use std::sync::Arc;

fn spec(kind: WorkItemKind) -> CreateWorkItem {
    CreateWorkItem {
        kind,
        title: "original".into(),
        parent: None,
        status: KanbanStatus::Todo,
    }
}

#[test]
fn topic_association_and_retitle_are_persisted_and_tracked() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let config = TopicId::new("topic:example").unwrap();
    store
        .create_topic(TopicConfig {
            id: config.clone(),
            kind: TopicKind::General,
            memory_id: "topic-example".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
        })
        .unwrap();
    let legacy = store.create_item(spec(WorkItemKind::Topic)).unwrap();
    assert_eq!(store.get_topic_config(&legacy.id).unwrap(), None);
    store.set_topic_config(&legacy.id, &config).unwrap();
    let topic = store
        .create_topic_item(spec(WorkItemKind::Topic), &config)
        .unwrap();
    let task = store
        .create_item(CreateWorkItem {
            parent: Some(topic.id),
            ..spec(WorkItemKind::Task)
        })
        .unwrap();
    assert!(store.set_topic_config(&task.id, &config).is_err());
    assert!(
        store
            .set_topic_config(&topic.id, &TopicId::new("topic:missing").unwrap())
            .is_err()
    );
    let seq = store.changes_since(0, 100).unwrap().last().unwrap().seq;
    let renamed = store.retitle_item(&task.id, "renamed").unwrap();
    assert_eq!(renamed.title, "renamed");
    assert_eq!(renamed.revision, 1);
    assert!(
        store
            .changes_since(seq, 100)
            .unwrap()
            .iter()
            .any(|change| change.entity_id == task.id.0.to_string())
    );
    drop(store);
    let reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    assert_eq!(
        reopened.get_topic_config(&legacy.id).unwrap(),
        Some(config.clone())
    );
    assert_eq!(reopened.get_topic_config(&topic.id).unwrap(), Some(config));
    assert_eq!(
        reopened.get_item(&task.id).unwrap().unwrap().title,
        "renamed"
    );
}
