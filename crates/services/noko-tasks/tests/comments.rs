use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, TaskStore, WorkItem, WorkItemKind,
};
use std::sync::Arc;

fn item(store: &SqliteTaskStore) -> WorkItem {
    store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "item".into(),
            parent: None,
            status: KanbanStatus::Backlog,
        })
        .unwrap()
}

#[test]
fn threaded_reply_roundtrip() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let item = item(&store);
    let root = store.add_comment(&item.id, "root", None).unwrap();
    let reply = store
        .add_comment(&item.id, "reply", Some(&root.id))
        .unwrap();
    drop(store);
    let reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let comments = reopened.list_comments(&item.id).unwrap();
    assert!(comments.iter().any(|comment| comment.id == root.id
        && comment.body == "root"
        && comment.parent_comment_id.is_none()));
    assert!(comments.iter().any(|comment| comment.id == reply.id
        && comment.body == "reply"
        && comment.parent_comment_id == Some(root.id)));
}

#[test]
fn promote_comment_once() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let item = item(&store);
    let comment = store.add_comment(&item.id, "subtask", None).unwrap();
    let promoted = store.promote_comment_to_subtask(&comment.id).unwrap();
    assert_eq!(promoted.title, "subtask");
    assert!(
        store
            .list_view(&item.id)
            .unwrap()
            .iter()
            .any(|child| child.id == promoted.id)
    );
    assert!(matches!(
        store.promote_comment_to_subtask(&comment.id),
        Err(TaskError::AlreadyPromoted)
    ));
    assert_eq!(store.list_view(&item.id).unwrap().len(), 1);
}

#[test]
fn link_drone_and_note_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let item = item(&store);
    for _ in 0..2 {
        store.link_drone(&item.id, "drone-1").unwrap();
        store.link_note(&item.id, "note-1").unwrap();
    }
    let db = rusqlite::Connection::open(path).unwrap();
    let count: i64 = db
        .query_row(
            "SELECT count(*) FROM item_links WHERE item_id = ?1",
            [item.id.0.to_string()],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 2);
}
