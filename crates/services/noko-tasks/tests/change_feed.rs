use noko_clock::SystemClock;
use noko_tasks::{CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, WorkItemKind};
use std::sync::Arc;

#[test]
fn feed_is_durable_paginated_and_rolls_back_with_mutations() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "task".into(),
            parent: None,
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let first = store.changes_since(0, 1).unwrap();
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].entity_id, item.id.0.to_string());
    assert!(store.set_status(&item.id, KanbanStatus::Done, 99).is_err());
    assert!(store.changes_since(first[0].seq, 10).unwrap().is_empty());
    store.link_drone(&item.id, "drone-1").unwrap();
    store.link_note(&item.id, "note-1").unwrap();
    assert_eq!(store.list_drone_links(&item.id).unwrap(), vec!["drone-1"]);
    assert_eq!(store.list_note_links(&item.id).unwrap(), vec!["note-1"]);
    let later = store.changes_since(first[0].seq, 10).unwrap();
    assert_eq!(later.len(), 2);
    drop(store);
    let reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    assert_eq!(reopened.changes_since(first[0].seq, 10).unwrap(), later);
    assert_eq!(reopened.get_item(&item.id).unwrap(), Some(item));
}
