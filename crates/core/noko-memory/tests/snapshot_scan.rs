use noko_clock::{Clock, FakeClock, SystemClock};
use noko_memory::store::{MemoryId, MemoryStore, snapshot::SnapshotAction};
use serde_json::json;

#[test]
fn scan_is_bounded_sorted_scoped_expiring_and_persistent() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = FakeClock::new(SystemClock.now());
    let id = MemoryId::new("memory").unwrap();
    let store = MemoryStore::new(&root, &clock);
    let committed = store
        .snapshot(
            &id,
            "flow",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Commit {
                expected: None,
                value: &json!({"v":1}),
            },
        )
        .unwrap()
        .snapshot
        .unwrap();
    for label in ["z", "a", "m"] {
        store
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::Retain {
                    expected: &committed.head,
                    label,
                    ttl: None,
                    labels: None,
                },
            )
            .unwrap();
    }
    store
        .snapshot(
            &id,
            "flow",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Retain {
                expected: &committed.head,
                label: "expired",
                ttl: Some(60),
                labels: None,
            },
        )
        .unwrap();
    clock.advance(std::time::Duration::from_secs(60));
    let result = store
        .snapshot_scan(&id, "flow", Some("node"), "checkpoint", 1, 2, 1000)
        .unwrap();
    assert_eq!(result.pages.len(), 2);
    assert_eq!(result.pages[0][0].label, "a");
    assert_eq!(result.pages[1][0].label, "m");
    assert_eq!(result.pages[0][0].value, json!({"v":1}));
    assert!(result.has_more);
    for (workflow, node, tag) in [
        ("other", Some("node"), "checkpoint"),
        ("flow", Some("other"), "checkpoint"),
        ("flow", None, "checkpoint"),
        ("flow", Some("node"), "other"),
    ] {
        let isolated = store
            .snapshot_scan(&id, workflow, node, tag, 10, 2, 1000)
            .unwrap();
        assert!(isolated.pages.is_empty());
        assert!(!isolated.has_more);
    }
    assert!(
        store
            .snapshot_scan(&id, "flow", Some("node"), "checkpoint", 0, 1, 1000)
            .is_err()
    );
    assert!(
        store
            .snapshot_scan(&id, "flow", Some("node"), "checkpoint", 1, 11, 1000)
            .is_err()
    );
    drop(store);
    let reopened = MemoryStore::new(&root, &clock);
    let all = reopened
        .snapshot_scan(&id, "flow", Some("node"), "checkpoint", 2, 2, 1000)
        .unwrap();
    assert_eq!(
        all.pages
            .iter()
            .flatten()
            .map(|entry| entry.label.as_str())
            .collect::<Vec<_>>(),
        vec!["a", "m", "z"]
    );
    assert!(!all.has_more);
}
