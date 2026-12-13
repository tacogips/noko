mod common;

use noko_knowledge::KnowledgeStore;
use noko_search::{
    SearchIndex,
    adapters::graph_edges,
    retrieve::{RetrievalQuery, SearchScope},
};
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemId, WorkItemKind,
};
use std::sync::Arc;

fn create(
    store: &SqliteTaskStore,
    kind: WorkItemKind,
    parent: Option<WorkItemId>,
    title: &str,
) -> WorkItemId {
    store
        .create_item(CreateWorkItem {
            kind,
            title: title.into(),
            parent,
            status: KanbanStatus::Todo,
        })
        .unwrap()
        .id
}

#[test]
fn real_store_tasks_follow_primary_topic_and_paging_and_graph() {
    let root = tempfile::tempdir().unwrap();
    let task_path = root.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&task_path, Arc::new(noko_clock::SystemClock)).unwrap();
    let topic_a = create(&store, WorkItemKind::Topic, None, "topic a");
    let topic_b = create(&store, WorkItemKind::Topic, None, "topic b");
    let config_a = TopicId::new("topic:alpha").unwrap();
    let config_b = TopicId::new("topic:beta").unwrap();
    for (item, config) in [(topic_a, &config_a), (topic_b, &config_b)] {
        store
            .create_topic(TopicConfig {
                id: config.clone(),
                kind: TopicKind::General,
                memory_id: config.as_str().replacen(':', "-", 1),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: TopicSandboxCeiling::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        store.set_topic_config(&item, config).unwrap();
    }
    let folder = create(&store, WorkItemKind::Folder, Some(topic_a), "folder");
    let task = create(&store, WorkItemKind::Task, Some(folder), "needle task");
    store.add_location(&task, &topic_b).unwrap();
    assert_eq!(store.primary_ancestor_topic(&task).unwrap(), Some(topic_a));
    for i in 0..513 {
        store.set_status(&task, KanbanStatus::Todo, i).unwrap();
    }
    let (_knowledge_dir, knowledge) = common::knowledge_store();
    let note1 = knowledge
        .upsert_note(common::note("# first", Some("a")))
        .unwrap();
    let note2 = knowledge
        .upsert_note(common::note("# second", Some("a")))
        .unwrap();
    store.link_note(&task, &note1.id.0.to_string()).unwrap();
    knowledge.add_link(note1.id, note2.id, "link").unwrap();
    let edges = graph_edges(&store, &knowledge).unwrap();
    assert!(edges.contains(&(format!("item:{}", task.0), format!("note:{}", note1.id.0))));
    assert!(edges.contains(&(
        format!("note:{}", note1.id.0),
        format!("note:{}", note2.id.0)
    )));
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync_from_stores(&store, &knowledge).unwrap();
    assert!(index.applied_seq("tasks").unwrap() > 512);
    let mut query = RetrievalQuery {
        text: "needle".into(),
        topic: Some(config_a.to_string()),
        allowed_topics: vec![config_a.to_string(), config_b.to_string()],
        classes: vec![],
        limit: 50,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 1);
    query.topic = Some(topic_a.0.to_string());
    query.allowed_topics.push(topic_a.0.to_string());
    assert!(index.retrieve(&query, &[]).unwrap().is_empty());
    query.topic = Some(config_a.to_string());
    store.move_item(&folder, Some(&topic_b)).unwrap();
    index.sync_from_stores(&store, &knowledge).unwrap();
    assert!(index.retrieve(&query, &[]).unwrap().is_empty());
    query.topic = Some(config_b.to_string());
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 1);
    drop(store);
    // The task store is still owned by the legacy engine (auto-vacuum files,
    // which Turso opens read-only) until d41-06 migrates noko-tasks; edit it
    // through that same engine so one engine owns the live file.
    let db = noko_sqlitex::Database::open(
        &task_path,
        noko_sqlitex::OpenMode::ReadWriteExisting,
        &noko_sqlitex::SqliteOptions {
            require_jsonb: false,
            enable_foreign_keys: false,
            ..noko_sqlitex::SqliteOptions::default()
        },
        Default::default(),
    )
    .unwrap();
    for sql in [
        "DELETE FROM item_links WHERE item_id=?1",
        "DELETE FROM work_item_edges WHERE child_id=?1",
        "DELETE FROM work_items WHERE id=?1",
    ] {
        db.connection().execute(sql, [task.0.to_string()]).unwrap();
    }
    drop(db);
    let store = SqliteTaskStore::open(&task_path, Arc::new(noko_clock::SystemClock)).unwrap();
    index.sync_from_stores(&store, &knowledge).unwrap();
    assert!(index.retrieve(&query, &[]).unwrap().is_empty());
    assert!(
        !graph_edges(&store, &knowledge)
            .unwrap()
            .iter()
            .any(|(src, _)| src == &format!("item:{}", task.0))
    );
}

#[test]
fn repeated_changes_to_one_item_yield_one_change_with_last_seq() {
    use noko_search::{TaskChangeFeed, adapters::StoreTaskChangeFeed};
    let root = tempfile::tempdir().unwrap();
    let task_path = root.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&task_path, Arc::new(noko_clock::SystemClock)).unwrap();
    let first = create(&store, WorkItemKind::Task, None, "first needle");
    let second = create(&store, WorkItemKind::Task, None, "second needle");
    for i in 0..5 {
        store.set_status(&first, KanbanStatus::Todo, i).unwrap();
    }
    let all = store.changes_since(0, 10_000).unwrap();
    let last_first = all
        .iter()
        .filter(|c| c.entity_id == first.0.to_string())
        .map(|c| c.seq)
        .max()
        .unwrap();
    let last_overall = all.iter().map(|c| c.seq).max().unwrap();
    assert!(
        all.iter()
            .filter(|c| c.entity_id == first.0.to_string())
            .count()
            > 1
    );

    let feed = StoreTaskChangeFeed { store: &store };
    let changes = feed.changes_since(0).unwrap();
    // One change per item, ascending by seq, ending at the final emitted seq.
    assert_eq!(changes.len(), 2);
    assert!(changes.windows(2).all(|w| w[0].seq < w[1].seq));
    assert_eq!(changes.last().unwrap().seq, last_overall);
    let first_change = changes
        .iter()
        .find(|c| c.doc_key == format!("item:{}", first.0))
        .unwrap();
    assert_eq!(first_change.seq, last_first);
    assert_eq!(
        first_change.document.as_ref().unwrap().title,
        "first needle"
    );
    assert!(
        changes
            .iter()
            .any(|c| c.doc_key == format!("item:{}", second.0))
    );

    // Final index state and watermark match the unique items.
    let (_knowledge_dir, knowledge) = common::knowledge_store();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync_from_stores(&store, &knowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), last_overall);
    let query = RetrievalQuery {
        text: "needle".into(),
        topic: None,
        allowed_topics: vec!["owner:local".into()],
        classes: vec![],
        limit: 50,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 2);
}
