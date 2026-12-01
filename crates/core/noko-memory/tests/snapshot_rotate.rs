use noko_clock::{Clock, FakeClock, SystemClock};
use noko_memory::store::{MemoryId, MemoryStore, snapshot::SnapshotAction};
use serde_json::json;

#[test]
fn rotation_is_atomic_scoped_expiring_and_persistent() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = FakeClock::new(SystemClock.now());
    let id = MemoryId::new("memory").unwrap();
    let store = MemoryStore::new(&root, &clock);
    let mut head = None;
    for (v, label) in [(1, "old"), (2, "new"), (3, "expired")] {
        let snapshot = store
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::Commit {
                    expected: head.as_ref(),
                    value: &json!({"v":v}),
                },
            )
            .unwrap()
            .snapshot
            .unwrap();
        store
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::Retain {
                    expected: &snapshot.head,
                    label,
                    ttl: (v == 3).then_some(60),
                    labels: None,
                },
            )
            .unwrap();
        head = Some(snapshot.head);
    }
    let other = store
        .snapshot(
            &id,
            "other",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Commit {
                expected: None,
                value: &json!(42),
            },
        )
        .unwrap()
        .snapshot
        .unwrap();
    store
        .snapshot(
            &id,
            "other",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Retain {
                expected: &other.head,
                label: "other",
                ttl: Some(60),
                labels: None,
            },
        )
        .unwrap();
    clock.advance(std::time::Duration::from_secs(60));
    assert!(
        store
            .snapshot_rotate(&id, "flow", Some("node"), "checkpoint", 257)
            .is_err()
    );
    let result = store
        .snapshot_rotate(&id, "flow", Some("node"), "checkpoint", 1)
        .unwrap();
    assert_eq!((result.expired, result.removed, result.retained), (1, 1, 1));
    drop(store);
    let store = MemoryStore::new(&root, &clock);
    let scan = store
        .snapshot_scan(&id, "flow", Some("node"), "checkpoint", 10, 1, 1000)
        .unwrap();
    assert_eq!(scan.pages[0][0].label, "new");
    let current = store
        .snapshot(
            &id,
            "flow",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Load,
        )
        .unwrap()
        .snapshot
        .unwrap();
    assert_eq!(current.head, head.unwrap());
    assert_eq!(current.value, json!({"v":3}));
    // The expired label in the other scope was not deleted by this rotation.
    let result = store
        .snapshot_rotate(&id, "other", Some("node"), "checkpoint", 0)
        .unwrap();
    assert_eq!(result.expired, 1);
}
