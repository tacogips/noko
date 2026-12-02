use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, TaskStore, WorkItem, WorkItemKind,
};
use std::sync::{Arc, Barrier};

fn create(store: &SqliteTaskStore, kind: WorkItemKind, parent: Option<&WorkItem>) -> WorkItem {
    store
        .create_item(CreateWorkItem {
            kind,
            title: "item".into(),
            parent: parent.map(|p| p.id),
            status: KanbanStatus::Backlog,
        })
        .unwrap()
}

#[test]
fn rejects_self_loop() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let item = create(&store, WorkItemKind::Task, None);
    assert!(matches!(
        store.add_location(&item.id, &item.id),
        Err(TaskError::CycleDetected)
    ));
}

#[test]
fn rejects_cycle_via_secondary_edge() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let a = create(&store, WorkItemKind::Folder, None);
    let b = create(&store, WorkItemKind::Folder, None);
    let c = create(&store, WorkItemKind::Task, Some(&b));
    store.add_location(&b.id, &a.id).unwrap();
    assert!(matches!(
        store.add_location(&a.id, &c.id),
        Err(TaskError::CycleDetected)
    ));
}

#[test]
fn location_cap_is_twenty() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let child = create(&store, WorkItemKind::Task, None);
    for _ in 0..20 {
        let parent = create(&store, WorkItemKind::Folder, None);
        store.add_location(&child.id, &parent.id).unwrap();
    }
    let extra = create(&store, WorkItemKind::Folder, None);
    assert!(matches!(
        store.add_location(&child.id, &extra.id),
        Err(TaskError::LocationLimitExceeded)
    ));
}

#[test]
fn concurrent_add_location_never_exceeds_cap() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let child = create(&store, WorkItemKind::Task, None);
    for _ in 0..19 {
        let parent = create(&store, WorkItemKind::Folder, None);
        store.add_location(&child.id, &parent.id).unwrap();
    }
    let parents = [
        create(&store, WorkItemKind::Folder, None),
        create(&store, WorkItemKind::Folder, None),
    ];
    let barrier = Arc::new(Barrier::new(2));
    let threads: Vec<_> = parents
        .into_iter()
        .map(|parent| {
            let store = SqliteTaskStore::open(
                &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
                Arc::new(SystemClock),
            )
            .unwrap();
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                store.add_location(&child.id, &parent.id)
            })
        })
        .collect();
    let results: Vec<_> = threads
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|result| matches!(result, Err(TaskError::LocationLimitExceeded)))
            .count(),
        1
    );
}

#[test]
fn move_rejects_descendant_target() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let a = create(&store, WorkItemKind::Folder, None);
    let b = create(&store, WorkItemKind::Folder, Some(&a));
    assert!(matches!(
        store.move_item(&a.id, Some(&b.id)),
        Err(TaskError::CycleDetected)
    ));
}

#[test]
fn topic_cannot_be_child() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        Arc::new(SystemClock),
    )
    .unwrap();
    let parent = create(&store, WorkItemKind::Folder, None);
    assert!(
        store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "topic".into(),
                parent: Some(parent.id),
                status: KanbanStatus::Backlog
            })
            .is_err()
    );
    let topic = create(&store, WorkItemKind::Topic, None);
    assert!(store.add_location(&topic.id, &parent.id).is_err());
    assert!(store.move_item(&topic.id, Some(&parent.id)).is_err());
}
