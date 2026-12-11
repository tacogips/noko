use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemKind, WorkspaceSyncMode,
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
fn topic_create_and_update_reject_host_only_review_gate_setting() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    for (name, enabled, accepted) in [("disabled", false, false), ("enabled", true, true)] {
        let mut config = TopicConfig {
            id: TopicId::new(format!("topic:{name}")).unwrap(),
            kind: TopicKind::General,
            memory_id: format!("topic-{name}"),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: Some(
                serde_json::from_value(serde_json::json!({"reviewGate":{"enabled":enabled}}))
                    .unwrap(),
            ),
        };
        assert_eq!(store.create_topic(config.clone()).is_ok(), accepted);
        if !accepted {
            config.autonomous_pool = None;
            store.create_topic(config.clone()).unwrap();
        }
        let (_, revision) = store.get_topic_versioned(&config.id).unwrap().unwrap();
        config.autonomous_pool = Some(
            serde_json::from_value(serde_json::json!({"reviewGate":{"enabled":enabled}})).unwrap(),
        );
        assert_eq!(store.update_topic(config, revision).is_ok(), accepted);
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
            autonomous_pool: None,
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
    let renamed = store.retitle_item(&task.id, "renamed", 0).unwrap();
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

#[test]
fn concurrent_first_anchor_resolutions_are_unique() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let config = TopicId::new("topic:race").unwrap();
    store
        .create_topic(TopicConfig {
            id: config.clone(),
            kind: TopicKind::General,
            memory_id: "topic-race".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let stores = [
        SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap(),
        SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap(),
    ];
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let handles: Vec<_> = stores
        .into_iter()
        .map(|store| {
            let barrier = barrier.clone();
            let config = config.clone();
            std::thread::spawn(move || {
                barrier.wait();
                store
                    .create_topic_item(spec(WorkItemKind::Topic), &config)
                    .unwrap()
                    .id
            })
        })
        .collect();
    let ids: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    assert_eq!(ids[0], ids[1]);
    let db = rusqlite::Connection::open(path).unwrap();
    let count: i64 = db
        .query_row(
            "SELECT COUNT(*) FROM work_items WHERE topic_config_id='topic:race'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn queries_use_current_rows_without_change_history() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let config = TopicId::new("topic:history").unwrap();
    store
        .create_topic(TopicConfig {
            id: config.clone(),
            kind: TopicKind::General,
            memory_id: "topic-history".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let anchor = store
        .create_topic_item(spec(WorkItemKind::Topic), &config)
        .unwrap();
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<3000) INSERT INTO change_log(entity_kind,entity_id,op) SELECT 'item','irrelevant','upsert' FROM n;").unwrap();
    let plan: String = db.query_row(r#"EXPLAIN QUERY PLAN SELECT id,kind,title,status,revision,created_at,updated_at FROM work_items WHERE kind = '"Topic"' AND topic_config_id = ?1 AND topic_config_id IS NOT NULL"#, [config.as_str()], |r| r.get(3)).unwrap();
    assert!(plan.contains("topic_anchor_unique"), "{plan}");
    db.execute_batch("DROP TABLE change_log;").unwrap();
    assert_eq!(
        store.find_topic_item(&config).unwrap().unwrap().id,
        anchor.id
    );
    assert_eq!(store.list_items(None).unwrap().len(), 1);
    assert_eq!(store.list_items(Some(KanbanStatus::Todo)).unwrap().len(), 1);
    assert!(
        store
            .list_items(Some(KanbanStatus::Done))
            .unwrap()
            .is_empty()
    );
}

#[test]
fn topic_update_rejects_stale_revision() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let id = TopicId::new("topic:revision").unwrap();
    store
        .create_topic(TopicConfig {
            id: id.clone(),
            kind: TopicKind::General,
            memory_id: "topic-revision".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let (mut config, revision) = store.get_topic_versioned(&id).unwrap().unwrap();
    config.delegatable_tags.push("rust".into());
    store.update_topic(config.clone(), revision).unwrap();
    assert!(matches!(
        store.update_topic(config, revision),
        Err(noko_tasks::TaskError::RevisionConflict)
    ));
    let (saved, next) = store.get_topic_versioned(&id).unwrap().unwrap();
    assert_eq!(next, revision + 1);
    assert_eq!(saved.delegatable_tags, ["rust"]);
}

#[test]
fn topic_update_allows_git_repo_sync_mode_change() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let id = TopicId::new("topic:repo").unwrap();
    store
        .create_topic(TopicConfig {
            id: id.clone(),
            kind: TopicKind::GitRepo {
                root_path: dir.path().to_path_buf(),
                default_remote: None,
                sync_mode: WorkspaceSyncMode::GitBundleDelta,
            },
            memory_id: "topic-repo".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let (mut config, revision) = store.get_topic_versioned(&id).unwrap().unwrap();
    if let TopicKind::GitRepo { sync_mode, .. } = &mut config.kind {
        *sync_mode = WorkspaceSyncMode::PreSyncedCheckout;
    } else {
        panic!("expected GitRepo topic");
    }
    store.update_topic(config.clone(), revision).unwrap();
    let (saved, next_revision) = store.get_topic_versioned(&id).unwrap().unwrap();
    assert_eq!(saved, config);
    assert_eq!(next_revision, revision + 1);
}

#[test]
fn topic_update_rejects_missing_and_kind_changes() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let mut config = TopicConfig {
        id: TopicId::new("topic:immutable").unwrap(),
        kind: TopicKind::General,
        memory_id: "topic-immutable".into(),
        delegatable_tags: vec![],
        allow_delegate_nodes: None,
        sandbox_ceiling: TopicSandboxCeiling::default(),
        preferred_workflows: vec![],
        autonomous_pool: None,
    };
    assert!(matches!(
        store.update_topic(config.clone(), 1),
        Err(noko_tasks::TaskError::NotFound)
    ));
    store.create_topic(config.clone()).unwrap();
    let (_, revision) = store.get_topic_versioned(&config.id).unwrap().unwrap();
    config.kind = TopicKind::Project { root_path: None };
    assert!(matches!(
        store.update_topic(config.clone(), revision),
        Err(noko_tasks::TaskError::InvalidInput(_))
    ));
    let (saved, saved_revision) = store.get_topic_versioned(&config.id).unwrap().unwrap();
    assert_eq!(saved.kind, TopicKind::General);
    assert_eq!(saved_revision, revision);
}

#[test]
fn retitle_item_guards_revision_and_title() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let task = store.create_item(spec(WorkItemKind::Task)).unwrap();
    let original = task.title.clone();
    // Success at the current revision bumps the revision.
    let renamed = store
        .retitle_item(&task.id, "first", task.revision)
        .unwrap();
    assert_eq!(renamed.title, "first");
    assert_eq!(renamed.revision, task.revision + 1);
    // A stale revision is a conflict and does not overwrite.
    assert!(matches!(
        store.retitle_item(&task.id, "stale", task.revision),
        Err(noko_tasks::TaskError::RevisionConflict)
    ));
    // Empty and whitespace-only titles are validation errors and do not write.
    for bad in ["", "   ", "\t\n"] {
        assert!(matches!(
            store.retitle_item(&task.id, bad, renamed.revision),
            Err(noko_tasks::TaskError::InvalidInput(_))
        ));
    }
    let after = store.get_item(&task.id).unwrap().unwrap();
    assert_eq!(after.title, "first");
    assert_eq!(after.revision, renamed.revision);
    assert_ne!(after.title, original);
}
