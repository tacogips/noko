use noko_clock::SystemClock;
use noko_memory::store::{MemoryId, MemoryStore, records::RecordInput, snapshot::SnapshotAction};
use serde_json::json;

#[test]
fn existing_records_and_pins_survive_reopen_and_cas_is_scoped() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let id = MemoryId::new("memory").unwrap();
    let store = MemoryStore::new(&root, &clock);
    let record = store
        .save_record(
            &id,
            "flow",
            &RecordInput {
                node_id: Some("node".into()),
                tags: vec!["checkpoint".into()],
                related_record_ids: vec![],
                files: None,
                payload: json!({"old":true}),
            },
        )
        .unwrap();
    let load = |store: &MemoryStore<'_>, workflow: &str, node: Option<&str>| {
        store
            .snapshot(
                &id,
                workflow,
                node,
                "checkpoint",
                1000,
                SnapshotAction::Load,
            )
            .unwrap()
            .snapshot
    };
    let first = load(&store, "flow", Some("node")).unwrap();
    assert_eq!(first.head.record_id, record.record_id);
    assert!(load(&store, "other", Some("node")).is_none());
    assert!(load(&store, "flow", Some("other")).is_none());
    store
        .snapshot(
            &id,
            "flow",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Retain {
                expected: &first.head,
                label: "keep",
                ttl: None,
                labels: None,
            },
        )
        .unwrap();
    let next = store
        .snapshot(
            &id,
            "flow",
            Some("node"),
            "checkpoint",
            1000,
            SnapshotAction::Commit {
                expected: Some(&first.head),
                value: &json!({"new":true}),
            },
        )
        .unwrap()
        .snapshot
        .unwrap();
    assert!(
        store
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::Commit {
                    expected: Some(&first.head),
                    value: &json!(3)
                }
            )
            .is_err()
    );
    assert!(
        store
            .snapshot(
                &id,
                "flow",
                None,
                "checkpoint",
                1000,
                SnapshotAction::Commit {
                    expected: Some(&next.head),
                    value: &json!(3)
                }
            )
            .is_err()
    );
    drop(store);
    let reopened = MemoryStore::new(&root, &clock);
    assert_eq!(
        load(&reopened, "flow", Some("node")).unwrap().value,
        json!({"new":true})
    );
    assert_eq!(
        reopened
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::LoadRetained { label: "keep" }
            )
            .unwrap()
            .snapshot
            .unwrap()
            .value,
        json!({"old":true})
    );
    assert!(
        reopened
            .snapshot(
                &id,
                "flow",
                Some("node"),
                "checkpoint",
                1,
                SnapshotAction::Release {
                    expected: &first.head,
                    label: "keep"
                }
            )
            .unwrap()
            .released
            .unwrap()
    );
    let absent = MemoryId::new("absent").unwrap();
    assert!(
        reopened
            .snapshot(
                &absent,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::Retain {
                    expected: &first.head,
                    label: "keep",
                    ttl: None,
                    labels: None
                }
            )
            .is_err()
    );
    assert!(
        reopened
            .snapshot(
                &absent,
                "flow",
                Some("node"),
                "checkpoint",
                1000,
                SnapshotAction::LoadRetained { label: "" }
            )
            .is_err()
    );
}
