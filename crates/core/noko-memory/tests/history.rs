#![forbid(unsafe_code)]
use noko_clock::SystemClock;
use noko_memory::store::{MemoryId, MemoryStore, RetirementScope, records::RecordInput};
use serde_json::json;

#[test]
fn scoped_retirement_rejects_mismatches_and_stale_heads() {
    let dir = tempfile::tempdir().unwrap();
    let clock = SystemClock;
    let root = dir.path().canonicalize().unwrap();
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("scoped").unwrap();
    let input = RecordInput {
        node_id: Some("n".into()),
        tags: vec!["one".into()],
        related_record_ids: vec![],
        files: None,
        payload: json!(1),
    };
    let record = store.save_record(&id, "w", &input).unwrap();
    store
        .update_record(&id, "w", None, record.record_id, &input)
        .unwrap();
    let tags = vec!["one".into()];
    let mut scope = RetirementScope {
        record_id: record.record_id,
        workflow_id: "w",
        node_id: "n",
        tags: &tags,
        through_version: 1,
        expected_head_version: 2,
    };
    scope.workflow_id = "other";
    assert!(store.retire_scoped(&id, &scope, false).is_err());
    scope.workflow_id = "w";
    scope.expected_head_version = 1;
    assert!(store.retire_scoped(&id, &scope, false).is_err());
    scope.expected_head_version = 2;
    assert_eq!(
        store.list_history(&id, record.record_id, 10).unwrap().len(),
        2
    );
    assert_eq!(store.retire_scoped(&id, &scope, true).unwrap(), 1);
    assert_eq!(store.retire_scoped(&id, &scope, false).unwrap(), 1);
    assert_eq!(
        store.list_history(&id, record.record_id, 10).unwrap().len(),
        1
    );
}

#[test]
fn history_restores_moves_and_checks_revision() {
    let dir = tempfile::tempdir().unwrap();
    let clock = SystemClock;
    let root = dir.path().canonicalize().unwrap();
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("history").unwrap();
    let mut input = RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload: json!(1),
    };
    let record = store.save_record(&id, "workflow", &input).unwrap();
    input.payload = json!(2);
    store
        .update_record(&id, "workflow", None, record.record_id, &input)
        .unwrap();
    let history = store.list_history(&id, record.record_id, 10).unwrap();
    assert_eq!(
        history.iter().map(|v| v.version).collect::<Vec<_>>(),
        vec![2, 1]
    );
    assert!(store.undo(&id, record.record_id, 1).is_err());
    let undone = store.undo(&id, record.record_id, 2).unwrap();
    assert_eq!(undone.record.payload, json!(1));
    assert_ne!(undone.version, undone.revision);
    assert!(store.redo(&id, record.record_id, undone.revision).is_err());
    let redone = store.redo(&id, record.record_id, undone.version).unwrap();
    assert_eq!(redone.record.payload, json!(2));
    let restored = store
        .restore_version(&id, record.record_id, 1, redone.version)
        .unwrap();
    assert_eq!(restored.version, 3);
    assert_eq!(restored.record.payload, json!(1));
    assert_eq!(
        store
            .retire_through(&id, record.record_id, 2, restored.version, true)
            .unwrap(),
        2
    );
    assert_eq!(
        store.list_history(&id, record.record_id, 10).unwrap().len(),
        3
    );
    assert_eq!(
        store
            .retire_through(&id, record.record_id, 2, restored.version, false)
            .unwrap(),
        2
    );
    assert_eq!(
        store.list_history(&id, record.record_id, 10).unwrap().len(),
        1
    );
}

#[test]
fn version_seven_migrates_existing_records() {
    let dir = tempfile::tempdir().unwrap();
    let db = rusqlite::Connection::open(dir.path().join("old.sqlite")).unwrap();
    db.execute_batch("CREATE TABLE memory_metadata(id TEXT PRIMARY KEY NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entries(id INTEGER PRIMARY KEY,workflow_id TEXT NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entry_references(entry_id INTEGER NOT NULL,referenced_at TEXT NOT NULL); CREATE TABLE memory_record_details(entry_id INTEGER PRIMARY KEY,node_id TEXT,registered_at TEXT NOT NULL,tags TEXT NOT NULL,related_ids TEXT NOT NULL,files TEXT NOT NULL); INSERT INTO memory_entries VALUES(1,'workflow','{\"x\":1}'); INSERT INTO memory_record_details VALUES(1,NULL,'2020-01-01','[]','[]','[]'); PRAGMA user_version=7;").unwrap();
    drop(db);
    let clock = SystemClock;
    let root = dir.path().canonicalize().unwrap();
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("old").unwrap();
    assert_eq!(
        store.show_version(&id, 1, 1).unwrap().record.payload,
        json!({"x":1})
    );
    let db = rusqlite::Connection::open(dir.path().join("old.sqlite")).unwrap();
    assert_eq!(
        db.pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))
            .unwrap(),
        9
    );
    let rows: i64 = db
        .query_row(
            "SELECT count(*) FROM memory_change_log WHERE entry_id=1 AND op='upsert'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(rows, 1);
    let instance: String = db
        .query_row(
            "SELECT instance_id FROM memory_store_meta WHERE id=1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(instance.len(), 32);
}

#[test]
fn concurrent_version_seven_opens_migrate_only_once() {
    let dir = tempfile::tempdir().unwrap();
    let db = rusqlite::Connection::open(dir.path().join("old.sqlite")).unwrap();
    db.execute_batch("CREATE TABLE memory_metadata(id TEXT PRIMARY KEY NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entries(id INTEGER PRIMARY KEY,workflow_id TEXT NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entry_references(entry_id INTEGER NOT NULL,referenced_at TEXT NOT NULL); CREATE TABLE memory_record_details(entry_id INTEGER PRIMARY KEY,node_id TEXT,registered_at TEXT NOT NULL,tags TEXT NOT NULL,related_ids TEXT NOT NULL,files TEXT NOT NULL); INSERT INTO memory_entries VALUES(1,'workflow','{\"x\":1}'); INSERT INTO memory_record_details VALUES(1,NULL,'2020-01-01','[]','[]','[]'); PRAGMA user_version=7;").unwrap();
    drop(db);
    let root = dir.path().canonicalize().unwrap();
    let barrier = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        let opens: Vec<_> = (0..2)
            .map(|_| {
                scope.spawn(|| {
                    let clock = SystemClock;
                    let store = MemoryStore::new(&root, &clock);
                    let id = MemoryId::new("old").unwrap();
                    barrier.wait();
                    store.list_history(&id, 1, 10).unwrap()
                })
            })
            .collect();
        for open in opens {
            let versions = open.join().unwrap();
            assert_eq!(versions.len(), 1);
            assert_eq!(versions[0].version, 1);
            assert_eq!(versions[0].revision, 1);
        }
    });
}

#[test]
fn history_applies_before_bound_before_limit() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("bounded").unwrap();
    let input = RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload: json!(1),
    };
    let record = store.save_record(&id, "workflow", &input).unwrap();
    let db = rusqlite::Connection::open(root.join("bounded.sqlite")).unwrap();
    db.execute_batch("WITH RECURSIVE versions(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM versions WHERE n<1100) INSERT INTO memory_record_versions SELECT 1,n,n-1,(SELECT record_json FROM memory_record_versions WHERE record_id=1 AND version=1) FROM versions;").unwrap();
    let versions = store
        .list_history_before(&id, record.record_id, 2, Some(4))
        .unwrap();
    assert_eq!(
        versions.iter().map(|v| v.version).collect::<Vec<_>>(),
        vec![3, 2]
    );
}

#[test]
fn pruning_newer_versions_never_reuses_version_numbers() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("monotonic").unwrap();
    let mut input = RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload: json!(1),
    };
    let record = store.save_record(&id, "workflow", &input).unwrap();
    input.payload = json!(2);
    store
        .update_record(&id, "workflow", None, record.record_id, &input)
        .unwrap();
    let current = store.undo(&id, record.record_id, 2).unwrap();
    assert_eq!(
        store
            .retire_through(&id, record.record_id, 2, current.version, false)
            .unwrap(),
        1
    );
    input.payload = json!(3);
    store
        .update_record(&id, "workflow", None, record.record_id, &input)
        .unwrap();
    let latest = store.current_version(&id, record.record_id).unwrap();
    assert_eq!(latest.version, 3);
    assert!(store.show_version(&id, record.record_id, 2).is_err());
}
