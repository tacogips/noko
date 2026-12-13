#![forbid(unsafe_code)]
use noko_clock::SystemClock;
use noko_memory::store::{
    MemoryChangeOp, MemoryEntry, MemoryError, MemoryId, MemoryStore, MemoryTextSearcher,
    SearchQuery, records::RecordInput, snapshot::SnapshotAction,
};
use serde_json::json;

#[test]
fn v8_migration_backfills_once_and_preserves_instance() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let db = rusqlite::Connection::open(root.join("old.sqlite")).unwrap();
    db.execute_batch("CREATE TABLE memory_entries(id INTEGER PRIMARY KEY,workflow_id TEXT NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entry_references(entry_id INTEGER NOT NULL,referenced_at TEXT NOT NULL); INSERT INTO memory_entries VALUES(4,'w','{}'),(1,'w','{}'); PRAGMA user_version=8;").unwrap();
    drop(db);
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("old").unwrap();
    let feed = store.changes_since(&id, 0, 10).unwrap();
    assert_eq!(
        feed.iter().map(|c| c.entry_id).collect::<Vec<_>>(),
        vec![1, 4]
    );
    let instance = store.db_instance_id(&id).unwrap().unwrap();
    assert_eq!(instance.len(), 32);
    assert_eq!(&instance[12..13], "4");
    assert!("89ab".contains(&instance[16..17]));
    assert_eq!(store.db_instance_id(&id).unwrap().unwrap(), instance);
    assert_eq!(store.changes_since(&id, 0, 10).unwrap().len(), 2);
}

#[test]
fn mutations_append_and_failed_transaction_rolls_back() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("feed").unwrap();
    let first = store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "w".into(),
                data: json!("first"),
            },
        )
        .unwrap();
    let mut input = RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload: json!("one"),
    };
    let record = store.save_record(&id, "w", &input).unwrap();
    input.payload = json!("two");
    store
        .update_record(&id, "w", None, record.record_id, &input)
        .unwrap();
    let undone = store.undo(&id, record.record_id, 2).unwrap();
    let redone = store.redo(&id, record.record_id, undone.version).unwrap();
    store
        .restore_version(&id, record.record_id, 1, redone.version)
        .unwrap();
    let snapshot = store
        .snapshot(
            &id,
            "w",
            None,
            "tag",
            1000,
            SnapshotAction::Commit {
                expected: None,
                value: &json!("snap"),
            },
        )
        .unwrap()
        .snapshot
        .unwrap();
    store
        .snapshot(
            &id,
            "w",
            None,
            "tag",
            1000,
            SnapshotAction::Commit {
                expected: Some(&snapshot.head),
                value: &json!("next"),
            },
        )
        .unwrap();
    let feed = store.changes_since(&id, 0, 100).unwrap();
    assert_eq!(feed.len(), 8);
    assert_eq!(feed[0].entry_id, first);
    assert!(feed.iter().all(|c| c.op == MemoryChangeOp::Upsert));
    assert!(feed.windows(2).all(|w| w[0].seq < w[1].seq));
    assert_eq!(store.changes_since(&id, feed[3].seq, 2).unwrap().len(), 2);
    let db = rusqlite::Connection::open(root.join("feed.sqlite")).unwrap();
    db.execute_batch("DROP TABLE memory_change_log").unwrap();
    assert!(
        store
            .save(
                &id,
                &MemoryEntry {
                    workflow_id: "w".into(),
                    data: json!("failure")
                }
            )
            .is_err()
    );
    let count: i64 = db
        .query_row(
            "SELECT count(*) FROM memory_entries WHERE data='\"failure\"'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn discovery_and_source_identity_are_non_creating_and_fail_closed() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("nested/memory");
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    assert!(!store.root_exists().unwrap());
    let source = store.source_id().unwrap();
    assert!(!root.exists());
    std::fs::create_dir_all(&root).unwrap();
    assert_eq!(source, store.source_id().unwrap());
    let id = MemoryId::new("memory").unwrap();
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "w".into(),
                data: json!(1),
            },
        )
        .unwrap();
    let kv = rusqlite::Connection::open(root.join("state.sqlite")).unwrap();
    kv.execute_batch("CREATE TABLE kv_entries(k TEXT)").unwrap();
    drop(kv);
    let cache = rusqlite::Connection::open(root.join("cache.sqlite")).unwrap();
    cache
        .execute_batch("PRAGMA application_id=1380533064")
        .unwrap();
    drop(cache);
    let legacy = rusqlite::Connection::open(root.join("legacy.sqlite")).unwrap();
    legacy
        .execute_batch("CREATE TABLE memory_entries(id INTEGER); PRAGMA user_version=8")
        .unwrap();
    drop(legacy);
    std::fs::write(root.join("media-bindings.cache.sqlite"), b"corrupt cache").unwrap();
    std::fs::copy(root.join("memory.sqlite"), root.join("backup.copy.sqlite")).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(root.join("memory.sqlite"), root.join("link.sqlite")).unwrap();
    assert_eq!(
        store
            .list_memory_ids()
            .unwrap()
            .iter()
            .map(MemoryId::as_str)
            .collect::<Vec<_>>(),
        vec!["legacy", "memory"]
    );
    std::fs::write(root.join("bad.sqlite"), b"not a database").unwrap();
    assert!(store.list_memory_ids().is_err());
    std::fs::remove_file(root.join("bad.sqlite")).unwrap();
    let future = rusqlite::Connection::open(root.join("future.sqlite")).unwrap();
    future
        .execute_batch("CREATE TABLE memory_entries(id INTEGER); PRAGMA user_version=10")
        .unwrap();
    drop(future);
    assert!(matches!(
        store.list_memory_ids(),
        Err(MemoryError::UnsupportedSchema(10))
    ));
}

struct MutatingSearcher {
    root: std::path::PathBuf,
}
impl MemoryTextSearcher for MutatingSearcher {
    fn search_memory_entries(
        &mut self,
        _: &MemoryStore<'_>,
        _: &MemoryId,
        _: &SearchQuery,
    ) -> Result<Vec<i64>, MemoryError> {
        let db = rusqlite::Connection::open(self.root.join("search.sqlite"))?;
        db.execute("UPDATE memory_entries SET data='\"Beta\"' WHERE id=1", [])?;
        Ok(vec![3, 2, 1, 2])
    }
}
#[test]
fn hydration_rechecks_current_text_and_workflow_before_references() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("search").unwrap();
    for workflow in ["wf1", "wf1", "wf2"] {
        store
            .save(
                &id,
                &MemoryEntry {
                    workflow_id: workflow.into(),
                    data: json!("Alpha"),
                },
            )
            .unwrap();
    }
    let mut searcher = MutatingSearcher { root: root.clone() };
    let found = store
        .search(
            &id,
            &SearchQuery::new("Alpha").with_workflow("wf1"),
            &mut searcher,
        )
        .unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].workflow_id, "wf1");
    let db = rusqlite::Connection::open(root.join("search.sqlite")).unwrap();
    let refs: Vec<i64> = db
        .prepare("SELECT entry_id FROM memory_entry_references ORDER BY entry_id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert_eq!(refs, vec![2]);
    assert_eq!(
        store.get_entry(&id, 2).unwrap().unwrap().canonical_data,
        "\"Alpha\""
    );
}

#[test]
fn roots_reject_files_and_symlinks_without_creation() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let missing = base.join("missing");
    let store = MemoryStore::new(&missing, &clock);
    assert!(!store.root_exists().unwrap());
    assert!(store.list_memory_ids().unwrap().is_empty());
    let source = store.source_id().unwrap();
    assert!(!missing.exists());
    std::fs::create_dir(&missing).unwrap();
    assert!(store.root_exists().unwrap());
    assert_eq!(source, store.source_id().unwrap());

    let file = base.join("file");
    std::fs::write(&file, b"file").unwrap();
    let store = MemoryStore::new(&file, &clock);
    assert!(store.root_exists().is_err());
    assert!(store.source_id().is_err());
    assert!(store.list_memory_ids().is_err());
    let child = file.join("child");
    assert!(MemoryStore::new(&child, &clock).source_id().is_err());
    #[cfg(unix)]
    {
        let link = base.join("link");
        std::os::unix::fs::symlink(&missing, &link).unwrap();
        let store = MemoryStore::new(&link, &clock);
        assert!(store.root_exists().is_err());
        assert!(store.source_id().is_err());
        assert!(store.list_memory_ids().is_err());
        let child = link.join("child");
        assert!(MemoryStore::new(&child, &clock).source_id().is_err());
    }
}

#[test]
fn pinned_discovery_survives_root_replace_and_restore() {
    let temp = tempfile::tempdir().unwrap();
    let parent = temp.path().canonicalize().unwrap();
    let root = parent.join("memory");
    let backup = parent.join("memory-backup");
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("a").unwrap();
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "w".into(),
                data: json!("value"),
            },
        )
        .unwrap();
    let (pinned, ids) = store.list_memory_ids_pinned().unwrap().unwrap();
    assert_eq!(ids, vec![id.clone()]);
    std::fs::rename(&root, &backup).unwrap();
    std::fs::create_dir(&root).unwrap();
    assert_eq!(
        store.list_memory_ids_in_pinned_root(&pinned).unwrap(),
        vec![id.clone()]
    );
    std::fs::remove_dir(&root).unwrap();
    std::fs::rename(&backup, &root).unwrap();
    assert_eq!(store.list_memory_ids_pinned().unwrap().unwrap().1, vec![id]);
}

#[test]
fn pinned_feed_reads_original_database_after_root_replacement() {
    let temp = tempfile::tempdir().unwrap();
    let parent = temp.path().canonicalize().unwrap();
    let root = parent.join("memory");
    let backup = parent.join("backup");
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    let id = MemoryId::new("feed").unwrap();
    let entry_id = store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "workflow".into(),
                data: json!({"text": "original"}),
            },
        )
        .unwrap();
    let instance = store.db_instance_id(&id).unwrap().unwrap();
    let (pinned, _) = store.list_memory_ids_pinned().unwrap().unwrap();
    std::fs::rename(&root, &backup).unwrap();
    std::fs::create_dir(&root).unwrap();
    let (actual_instance, batch) = store
        .read_changes_in_pinned_root(&pinned, &id, 0, 10)
        .unwrap()
        .unwrap();
    assert_eq!(actual_instance, instance);
    assert_eq!(batch.len(), 1);
    assert_eq!(batch[0].0.entry_id, entry_id);
    assert_eq!(batch[0].0.op, MemoryChangeOp::Upsert);
    let entry = batch[0].1.as_ref().unwrap();
    assert_eq!(entry.workflow_id, "workflow");
    assert_eq!(entry.data, json!({"text": "original"}));
    assert!(
        store
            .read_changes_in_pinned_root(&pinned, &MemoryId::new("missing").unwrap(), 0, 10)
            .unwrap()
            .is_none()
    );
}
