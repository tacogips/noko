use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, WorkItem, WorkItemKind,
};
use std::sync::Arc;

fn create(
    store: &SqliteTaskStore,
    parent: Option<&WorkItem>,
    status: KanbanStatus,
    title: &str,
) -> WorkItem {
    store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: title.into(),
            parent: parent.map(|p| p.id),
            status,
        })
        .unwrap()
}

#[test]
fn board_lane_order_and_tiebreak() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let parent = create(&store, None, KanbanStatus::Backlog, "parent");
    let a = create(&store, Some(&parent), KanbanStatus::Todo, "a");
    let b = create(&store, Some(&parent), KanbanStatus::Todo, "b");
    let newer = create(&store, Some(&parent), KanbanStatus::Todo, "newer");
    let later_position = create(&store, Some(&parent), KanbanStatus::Todo, "later position");
    let done = create(&store, Some(&parent), KanbanStatus::Done, "done");
    let db = rusqlite::Connection::open(path).unwrap();
    db.execute(
        "UPDATE work_item_edges SET position = 0 WHERE parent_id = ?1",
        [parent.id.0.to_string()],
    )
    .unwrap();
    db.execute(
        "UPDATE work_items SET updated_at = '2020-01-01T00:00:00+00:00' WHERE id IN (?1, ?2)",
        [a.id.0.to_string(), b.id.0.to_string()],
    )
    .unwrap();
    db.execute(
        "UPDATE work_items SET updated_at = '2021-01-01T00:00:00+00:00' WHERE id = ?1",
        [newer.id.0.to_string()],
    )
    .unwrap();
    db.execute(
        "UPDATE work_item_edges SET position = 1 WHERE child_id = ?1",
        [later_position.id.0.to_string()],
    )
    .unwrap();
    let board = store.board_view(&parent.id).unwrap();
    assert_eq!(
        board
            .lanes
            .iter()
            .map(|lane| lane.status)
            .collect::<Vec<_>>(),
        KanbanStatus::ORDER
    );
    let todo = &board
        .lanes
        .iter()
        .find(|lane| lane.status == KanbanStatus::Todo)
        .unwrap()
        .items;
    let mut ids = [a.id.0.to_string(), b.id.0.to_string()];
    ids.sort();
    let actual = todo
        .iter()
        .map(|item| item.id.0.to_string())
        .collect::<Vec<_>>();
    assert_eq!(
        actual,
        vec![
            newer.id.0.to_string(),
            ids[0].clone(),
            ids[1].clone(),
            later_position.id.0.to_string()
        ]
    );
    assert_eq!(
        board
            .lanes
            .iter()
            .find(|lane| lane.status == KanbanStatus::Done)
            .unwrap()
            .items[0]
            .id,
        done.id
    );
}

#[test]
fn list_view_matches_children() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let parent = create(&store, None, KanbanStatus::Backlog, "parent");
    let a = create(&store, Some(&parent), KanbanStatus::Todo, "a");
    let b = create(&store, Some(&parent), KanbanStatus::Done, "b");
    let _other = create(&store, None, KanbanStatus::Todo, "other");
    let children = store.list_view(&parent.id).unwrap();
    assert_eq!(children.len(), 2);
    assert!(children.iter().any(|item| item.id == a.id));
    assert!(children.iter().any(|item| item.id == b.id));
}
