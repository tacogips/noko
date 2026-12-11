use noko_clock::SystemClock;
use noko_tasks::{
    CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, TaskStore, WorkItemKind,
};
use std::sync::Arc;

#[test]
fn tasks_vectors_match_lean() {
    // Parent -> child edges and attempted insertion match TaskKnowledgeModel.lean.
    type Edge = (usize, usize);
    let cases: Vec<(&str, Vec<Edge>, Edge, &str)> = vec![
        ("self loop", vec![], (1, 1), "cycle"),
        (
            "secondary cycle",
            vec![(4, 3), (1, 2), (2, 3)],
            (3, 1),
            "cycle",
        ),
        (
            "twenty-first parent",
            (1..=20).map(|p| (p, 100)).collect(),
            (21, 100),
            "limit",
        ),
        ("valid add", vec![(1, 2)], (2, 3), "ok"),
        ("duplicate", vec![(1, 2)], (1, 2), "ok"),
    ];
    for (name, edges, (parent, child), expected) in cases {
        let dir = tempfile::tempdir().unwrap();
        let store = SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap();
        let items: Vec<_> = (0..=100)
            .map(|_| {
                store
                    .create_item(CreateWorkItem {
                        kind: WorkItemKind::Folder,
                        title: "vector".into(),
                        parent: None,
                        status: KanbanStatus::Backlog,
                    })
                    .unwrap()
            })
            .collect();
        for (p, c) in edges {
            store.add_location(&items[c].id, &items[p].id).unwrap();
        }
        let result = store.add_location(&items[child].id, &items[parent].id);
        match expected {
            "cycle" => assert!(
                matches!(result, Err(TaskError::CycleDetected)),
                "{name}: {result:?}"
            ),
            "limit" => assert!(
                matches!(result, Err(TaskError::LocationLimitExceeded)),
                "{name}: {result:?}"
            ),
            "ok" => {
                result.unwrap();
                let children = store.list_view(&items[parent].id).unwrap();
                assert!(
                    children.iter().any(|item| item.id == items[child].id),
                    "{name}"
                );
                assert_eq!(
                    children
                        .iter()
                        .filter(|item| item.id == items[child].id)
                        .count(),
                    1,
                    "{name}"
                );
            }
            _ => unreachable!(),
        }
    }
}
