//! Concurrent first-use of one memory database.
mod support;
use noko_clock::SystemClock;
use noko_memory::store::{MemoryEntry, MemoryError, MemoryId, MemoryQuery, MemoryStore};
use serde_json::json;
use std::sync::Barrier;

fn entry(index: usize) -> MemoryEntry {
    MemoryEntry {
        workflow_id: "workflow".into(),
        data: json!(index),
    }
}

#[test]
fn concurrent_creators_all_succeed() {
    for _ in 0..20 {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let barrier = Barrier::new(8);
        std::thread::scope(|scope| {
            for index in 0..8 {
                let (root, barrier) = (&root, &barrier);
                scope.spawn(move || {
                    let store = MemoryStore::new(root, &SystemClock);
                    let id = MemoryId::new("shared").unwrap();
                    barrier.wait();
                    store.save(&id, &entry(index)).unwrap();
                });
            }
        });
        let store = MemoryStore::new(&root, &SystemClock);
        let id = MemoryId::new("shared").unwrap();
        assert_eq!(store.load_all_workflows(&id).unwrap().len(), 8);
        let db = support::raw(&root.join("shared.sqlite"));
        // Turso stores are greenfield WAL databases; incremental auto-vacuum is
        // unsupported by the engine.
        let journal_mode: String = db
            .pragma_query_value(None, "journal_mode", |row| row.get(0))
            .unwrap();
        assert_eq!(journal_mode, "wal");
    }
}

#[test]
fn unpublished_file_reads_as_absent_and_can_be_initialized() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::write(root.join("pending.sqlite"), []).unwrap();
    let store = MemoryStore::new(&root, &SystemClock);
    let id = MemoryId::new("pending").unwrap();
    let query = MemoryQuery::default();
    assert!(store.load(&id, &query).unwrap().is_empty());
    store.save(&id, &entry(1)).unwrap();
    assert_eq!(store.load(&id, &query).unwrap(), vec![entry(1)]);
}

#[test]
fn unversioned_foreign_database_is_rejected() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let db = support::raw(&root.join("foreign.sqlite"));
    db.execute_batch("CREATE TABLE other(value TEXT);").unwrap();
    drop(db);
    let store = MemoryStore::new(&root, &SystemClock);
    let id = MemoryId::new("foreign").unwrap();
    assert!(matches!(
        store.save(&id, &entry(1)),
        Err(MemoryError::UnsupportedSchema(0))
    ));
}
