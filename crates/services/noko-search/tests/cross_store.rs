mod common;

use std::sync::Arc;

use noko_knowledge::{KnowledgeStore, Provenance};
use noko_search::{
    SearchIndex,
    retrieve::{RetrievalQuery, SearchScope},
};
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicSandboxCeiling, WorkItemId, WorkItemKind,
};

struct Fixture {
    _root: tempfile::TempDir,
    _knowledge_root: tempfile::TempDir,
    tasks: SqliteTaskStore,
    knowledge: noko_knowledge::SqliteKnowledgeStore,
    topic: WorkItemId,
    topic_id: String,
    task: WorkItemId,
    note: noko_knowledge::NoteRecord,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let tasks = SqliteTaskStore::open(
            &root.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let create = |kind, parent, title: &str| {
            tasks
                .create_item(CreateWorkItem {
                    kind,
                    title: title.into(),
                    parent,
                    status: KanbanStatus::Todo,
                })
                .unwrap()
                .id
        };
        let topic_id = "topic:alpha".to_string();
        tasks
            .create_topic(TopicConfig {
                id: TopicId::new(&topic_id).unwrap(),
                kind: TopicKind::General,
                memory_id: "topic-alpha".into(),
                delegatable_tags: vec![],
                allow_delegate_nodes: None,
                sandbox_ceiling: TopicSandboxCeiling::default(),
                preferred_workflows: vec![],
                autonomous_pool: None,
            })
            .unwrap();
        let topic = create(WorkItemKind::Topic, None, "topic");
        tasks
            .set_topic_config(&topic, &TopicId::new(&topic_id).unwrap())
            .unwrap();
        let task = create(WorkItemKind::Task, Some(topic), "needle task");
        let (knowledge_root, knowledge) = common::knowledge_store();
        let note = knowledge
            .upsert_note(common::note("# needle note", Some(&topic_id)))
            .unwrap();
        Self {
            _root: root,
            _knowledge_root: knowledge_root,
            tasks,
            knowledge,
            topic,
            topic_id,
            task,
            note,
        }
    }

    fn index(&self) -> SearchIndex {
        let index_root = tempfile::tempdir_in(self._root.path()).unwrap().keep();
        let mut index = SearchIndex::open(&index_root.canonicalize().unwrap()).unwrap();
        index
            .sync_from_stores(&self.tasks, &self.knowledge)
            .unwrap();
        index
    }

    fn query(&self, text: &str) -> RetrievalQuery {
        RetrievalQuery {
            text: text.into(),
            topic: None,
            allowed_topics: vec![self.topic_id.clone()],
            classes: vec![],
            limit: 50,
            expand_graph: false,
            scope: SearchScope::All,
        }
    }
}

#[test]
fn rebuild_is_deterministic() {
    let fixture = Fixture::new();
    for _ in 0..6 {
        let item = fixture
            .tasks
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Task,
                title: "needle tie".into(),
                parent: Some(fixture.topic),
                status: KanbanStatus::Todo,
            })
            .unwrap();
        fixture
            .tasks
            .link_note(&item.id, &fixture.note.id.0.to_string())
            .unwrap();
    }
    let first = fixture.index();
    let second = fixture.index();
    let mut query = fixture.query("needle");
    query.expand_graph = true;
    let a = first
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    let b = second
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert_eq!(a.len(), 8);
    assert_eq!(a, b);
}

#[test]
fn item_note_link_expands_graph() {
    let fixture = Fixture::new();
    fixture
        .tasks
        .link_note(&fixture.task, &fixture.note.id.0.to_string())
        .unwrap();
    let index = fixture.index();
    let mut query = fixture.query("task");
    let plain = index
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert_eq!(plain.len(), 1);
    query.expand_graph = true;
    let expanded = index
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert!(
        expanded
            .iter()
            .any(|hit| hit.doc_key == format!("note:{}", fixture.note.id.0))
    );
}

#[test]
fn authorized_scope_across_both_stores() {
    let fixture = Fixture::new();
    let index = fixture.index();
    let mut query = fixture.query("needle");
    let hits = index
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert!(
        hits.iter()
            .any(|hit| hit.doc_key == format!("item:{}", fixture.task.0))
    );
    assert!(
        hits.iter()
            .any(|hit| hit.doc_key == format!("note:{}", fixture.note.id.0))
    );
    // A second real TopicConfig and Topic work item expose cross-store isolation.
    fixture
        .tasks
        .create_topic(TopicConfig {
            id: TopicId::new("topic:beta").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-beta".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let topic = fixture
        .tasks
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Topic,
            title: "beta".into(),
            parent: None,
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let topic_id = "topic:beta".to_string();
    fixture
        .tasks
        .set_topic_config(&topic.id, &TopicId::new(&topic_id).unwrap())
        .unwrap();
    let task = fixture
        .tasks
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "needle beta".into(),
            parent: Some(topic.id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let note = fixture
        .knowledge
        .upsert_note(common::note("# needle beta", Some(&topic_id)))
        .unwrap();
    let index = fixture.index();
    let alpha = index
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert_eq!(alpha.len(), 2);
    query.allowed_topics = vec![topic_id];
    let beta = index
        .retrieve_from_stores(&query, &fixture.tasks, &fixture.knowledge)
        .unwrap();
    assert_eq!(beta.len(), 2);
    assert!(
        beta.iter()
            .any(|hit| hit.doc_key == format!("item:{}", task.id.0))
    );
    assert!(
        beta.iter()
            .any(|hit| hit.doc_key == format!("note:{}", note.id.0))
    );
}

#[test]
fn incremental_sync_after_mutations() {
    let mut fixture = Fixture::new();
    let mut index = fixture.index();
    let query = fixture.query("needle");
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 2);
    fixture
        .knowledge
        .delete_note(
            fixture.note.id,
            Some(fixture.note.revision),
            Provenance::Human,
            false,
        )
        .unwrap();
    fixture
        .tasks
        .retitle_item(&fixture.task, "retitled task", 0)
        .unwrap();
    index
        .sync_from_stores(&fixture.tasks, &fixture.knowledge)
        .unwrap();
    let hits = index.retrieve(&query, &[]).unwrap();
    assert!(hits.is_empty());
    let retitled = fixture.query("retitled");
    assert_eq!(
        index.retrieve(&retitled, &[]).unwrap()[0].doc_key,
        format!("item:{}", fixture.task.0)
    );
    assert_eq!(
        index.retrieve(&retitled, &[]).unwrap(),
        fixture.index().retrieve(&retitled, &[]).unwrap()
    );
    let mut updated = common::note("# needle replacement", Some(&fixture.topic_id));
    updated.id = Some(fixture.note.id);
    fixture.note = fixture.knowledge.upsert_note(updated).unwrap();
    index
        .sync_from_stores(&fixture.tasks, &fixture.knowledge)
        .unwrap();
    // Re-upsert after a tombstone is supported by the store and restores the note.
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 1);
    assert_eq!(
        index.retrieve(&query, &[]).unwrap(),
        fixture.index().retrieve(&query, &[]).unwrap()
    );
}

#[test]
fn nearest_primary_topic_controls_task_scope() {
    let fixture = Fixture::new();
    let beta_id = TopicId::new("topic:beta").unwrap();
    fixture
        .tasks
        .create_topic(TopicConfig {
            id: beta_id.clone(),
            kind: TopicKind::General,
            memory_id: "topic-beta".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    let create = |kind, parent, title: &str| {
        fixture
            .tasks
            .create_item(CreateWorkItem {
                kind,
                title: title.into(),
                parent,
                status: KanbanStatus::Todo,
            })
            .unwrap()
            .id
    };
    let nested = create(WorkItemKind::Topic, None, "nested");
    fixture.tasks.set_topic_config(&nested, &beta_id).unwrap();
    let folder = create(WorkItemKind::Folder, Some(nested), "folder");
    let task = create(WorkItemKind::Task, Some(folder), "unique nested needle");
    fixture.tasks.add_location(&task, &fixture.topic).unwrap();
    let index = fixture.index();
    let mut query = fixture.query("unique");
    assert!(index.retrieve(&query, &[]).unwrap().is_empty());
    query.allowed_topics = vec![beta_id.to_string()];
    let hits = index.retrieve(&query, &[]).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].doc_key, format!("item:{}", task.0));
}
