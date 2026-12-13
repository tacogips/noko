mod support;
use noko_memory::kvstore::{KvError, KvStore};
use serde_json::json;

#[test]
fn migrates_legacy_rows_and_preserves_timestamps() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let db = support::raw(&root.join("test.sqlite"));
    db.execute_batch("CREATE TABLE kv_entries (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope,key)); INSERT INTO kv_entries VALUES ('scope','old','null');").unwrap();
    drop(db);
    let store = KvStore::new(&root, "test").unwrap();
    assert_eq!(store.get("scope", "old").unwrap(), Some(json!(null)));
    assert_eq!(
        store.get_entry("scope", "old").unwrap().unwrap().created_at,
        ""
    );
    let first = store.set("scope", "new", &json!(1), "first").unwrap();
    let second = store.set("scope", "new", &json!(2), "second").unwrap();
    assert_eq!(first.created_at, "first");
    assert_eq!(second.created_at, "first");
    assert_eq!(second.updated_at, "second");
    assert_eq!(store.get("scope", "new").unwrap(), Some(json!(2)));
    assert!(store.delete("scope", "new").unwrap());
    assert!(!store.delete("scope", "new").unwrap());
}

#[test]
fn literal_prefix_pagination_and_atomic_compare_exchange() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = KvStore::new(&root, "test").unwrap();
    for key in ["a%1", "a%2", "a_3", "a\0z"] {
        store.set("scope", key, &json!(1), "time").unwrap();
    }
    let records = store.list("scope", "a%", 1, 1).unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].key, "a%2");
    assert_eq!(store.list("scope", "a\0", 10, 0).unwrap()[0].key, "a\0z");
    assert!(store.list("scope", "", 0, 0).is_err());
    assert!(store.list("scope", "", 1001, 0).is_err());
    assert!(
        store
            .compare_exchange("scope", "a%1", Some(&json!(1)), Some(&json!(2)))
            .unwrap()
    );
    assert!(
        !store
            .compare_exchange("scope", "a%1", Some(&json!(1)), None)
            .unwrap()
    );
    assert_eq!(store.get("scope", "a%1").unwrap(), Some(json!(2)));
}

#[test]
fn bounded_compare_exchange_preserves_large_values_and_null_distinction() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = KvStore::new(&root, "test").unwrap();
    let large = json!("ö".repeat(8));
    store.set("s", "large", &large, "time").unwrap();
    assert!(matches!(
        store.compare_exchange_bounded("s", "large", Some(&large), None, 16),
        Err(KvError::ValueTooLarge)
    ));
    assert_eq!(store.get("s", "large").unwrap(), Some(large.clone()));
    assert!(matches!(
        store.compare_exchange_bounded("s", "missing", None, Some(&large), 16),
        Err(KvError::ValueTooLarge)
    ));
    assert_eq!(store.get("s", "missing").unwrap(), None);
    let null = json!(null);
    assert!(
        store
            .compare_exchange_bounded("s", "missing", None, Some(&null), 4)
            .unwrap()
    );
    assert!(
        !store
            .compare_exchange_bounded("s", "missing", None, None, 4)
            .unwrap()
    );
    assert!(
        store
            .compare_exchange_bounded("s", "missing", Some(&null), None, 4)
            .unwrap()
    );
}

#[test]
fn bounded_reads_reject_oversized_and_aggregate_data() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = KvStore::new(&root, "test").unwrap();
    store.set("s", "a", &json!(1), "t").unwrap();
    store.set("s", "b", &json!(2), "t").unwrap();
    assert!(store.get_entry_bounded("s", "a", 3).is_err());
    assert!(store.get_entry_bounded("s", "a", 4).unwrap().is_some());
    assert!(store.list_bounded("s", "", 10, 0, 7).is_err());
    assert_eq!(store.list_bounded("s", "", 10, 0, 8).unwrap().len(), 2);
    store.set("s", "large", &json!("oversized"), "t").unwrap();
    assert!(store.get_entry_bounded("s", "large", 8).is_err());
    assert!(store.list_bounded("s", "large", 10, 0, 8).is_err());
    store
        .set("s", "timestamp", &json!(0), "very-long-timestamp")
        .unwrap();
    assert!(store.get_entry_bounded("s", "timestamp", 20).is_err());
    assert!(
        store
            .set_bounded("s", "timestamp", &json!(1), "t", 20)
            .is_err()
    );
    assert_eq!(store.get("s", "timestamp").unwrap(), Some(json!(0)));
    assert!(store.set_bounded("s", "c", &json!(3), "t", 4).is_ok());
}

#[test]
fn cancellation_while_waiting_for_write_lock_preserves_existing_value() {
    use std::{sync::mpsc, thread, time::Duration};
    use tokio_util::sync::CancellationToken;

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = KvStore::new(&root, "test").unwrap();
    store.set("scope", "key", &json!(1), "first").unwrap();
    let lock = support::raw(&root.join("test.sqlite"));
    lock.execute_batch("BEGIN IMMEDIATE").unwrap();
    for delete in [false, true] {
        let cancel = CancellationToken::new();
        let worker_cancel = cancel.clone();
        let worker_store = store.clone();
        let (started, waiting) = mpsc::channel();
        let (finished, result) = mpsc::channel();
        let worker = thread::spawn(move || {
            started.send(()).unwrap();
            let outcome = if delete {
                worker_store
                    .delete_cancellable("scope", "key", &worker_cancel)
                    .map(|_| ())
            } else {
                worker_store
                    .set_bounded_cancellable(
                        "scope",
                        "key",
                        &json!(2),
                        "second",
                        1000,
                        &worker_cancel,
                    )
                    .map(|_| ())
            };
            finished.send(outcome).unwrap();
        });
        waiting.recv().unwrap();
        assert!(matches!(
            result.recv_timeout(Duration::from_millis(100)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ));
        cancel.cancel();
        assert!(matches!(
            result.recv_timeout(Duration::from_secs(2)).unwrap(),
            Err(KvError::Cancelled)
        ));
        worker.join().unwrap();
    }
    lock.execute_batch("ROLLBACK").unwrap();
    let record = store.get_entry("scope", "key").unwrap().unwrap();
    assert_eq!(record.value, json!(1));
    assert_eq!(record.updated_at, "first");
}

fn kv_fixture(root: &std::path::Path, sql: &str) -> std::path::PathBuf {
    let path = root.join("legacy.sqlite");
    support::raw(&path).execute_batch(sql).unwrap();
    path
}

#[test]
fn refuses_rollback_journal_legacy_file_without_mutation() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = kv_fixture(
        &root,
        "CREATE TABLE kv_entries (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope,key)); INSERT INTO kv_entries VALUES ('scope','old','1');",
    );
    support::make_rollback_journal_legacy(&path, &support::options());
    let before = std::fs::read(&path).unwrap();
    let store = KvStore::new(&root, "legacy").unwrap();
    for _ in 0..2 {
        assert!(matches!(
            store.get("scope", "old"),
            Err(KvError::Sqlite(
                noko_sqlitex::turso::SqlitexError::CantOpen(_)
            ))
        ));
        support::assert_untouched(&path, &before);
        assert!(store.set("scope", "new", &json!(2), "time").is_err());
        support::assert_untouched(&path, &before);
    }
}

#[test]
fn refuses_unsupported_version_without_creating_sidecars() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = kv_fixture(&root, "PRAGMA user_version = 3");
    support::checkpoint_alone(&path, &support::options());
    let before = std::fs::read(&path).unwrap();
    let store = KvStore::new(&root, "legacy").unwrap();
    assert!(matches!(
        store.get("scope", "key"),
        Err(KvError::UnsupportedSchema)
    ));
    support::assert_untouched(&path, &before);
}
