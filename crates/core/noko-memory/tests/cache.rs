use noko_memory::cache::{CacheError, CachePolicy, CachePut, CacheReference, CacheStore};
use serde_json::json;

fn private_tempdir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    dir
}

const NOW: i64 = 1_700_000_000_000;
#[cfg(unix)]
#[test]
fn orphan_sidecars_block_fresh_creation_without_mutation() {
    use std::os::unix::fs::{MetadataExt, symlink};

    for (suffix, kind) in [
        ("-wal", "file"),
        ("-shm", "file"),
        ("-journal", "directory"),
        ("-journal", "symlink"),
    ] {
        let tmp = private_tempdir();
        let main = tmp.path().join("fresh.cache.sqlite");
        let sidecar = tmp.path().join(format!("fresh.cache.sqlite{suffix}"));
        match kind {
            "file" => std::fs::write(&sidecar, b"orphan bytes").unwrap(),
            "directory" => std::fs::create_dir(&sidecar).unwrap(),
            "symlink" => symlink("missing-target", &sidecar).unwrap(),
            _ => unreachable!(),
        }
        let before = std::fs::symlink_metadata(&sidecar).unwrap();
        let store = CacheStore::new(tmp.path());
        for _ in 0..2 {
            assert!(matches!(
                store.put("fresh", "scope", &[put("key", 1)], NOW),
                Err(CacheError::ForeignDatabase)
            ));
            assert!(!main.exists());
            let after = std::fs::symlink_metadata(&sidecar).unwrap();
            assert_eq!(
                (before.dev(), before.ino(), before.mode()),
                (after.dev(), after.ino(), after.mode())
            );
            match kind {
                "file" => assert_eq!(std::fs::read(&sidecar).unwrap(), b"orphan bytes"),
                "symlink" => assert_eq!(
                    std::fs::read_link(&sidecar).unwrap(),
                    std::path::Path::new("missing-target")
                ),
                _ => assert!(after.is_dir()),
            }
        }
    }
}

fn put(key: &str, value: i64) -> CachePut {
    CachePut {
        key: key.into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: json!({"value":value}),
        protect_from_eviction: false,
    }
}
#[test]
fn reopen_isolates_owner_and_scope() {
    let tmp = private_tempdir();
    let a = CacheStore::new(tmp.path().join("a"));
    a.put("example", "one", &[put("key", 1)], NOW).unwrap();
    let reopened = CacheStore::new(tmp.path().join("a"));
    let hit = reopened
        .get("example", "one", &["key".into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(
        hit.results[0].entry.as_ref().unwrap().payload,
        Some(json!({"value":1}))
    );
    assert_eq!(
        reopened
            .get("example", "two", &["key".into()], NOW, 65536, false)
            .unwrap()
            .results[0]
            .status,
        "miss"
    );
    let b = CacheStore::new(tmp.path().join("b"));
    assert_eq!(
        b.get("example", "one", &["key".into()], NOW, 65536, false)
            .unwrap()
            .results[0]
            .status,
        "miss"
    );
}
#[test]
fn concurrent_new_cache_writers_retry_and_share_publication() {
    let tmp = private_tempdir();
    let root = tmp.path().to_owned();
    let start = std::sync::Arc::new(std::sync::Barrier::new(4));
    std::thread::scope(|scope| {
        for i in 0..4 {
            let store = CacheStore::new(&root);
            let start = start.clone();
            scope.spawn(move || {
                start.wait();
                for _ in 0..500 {
                    match store.put("concurrent", "scope", &[put(&format!("key{i}"), i)], NOW) {
                        Ok(_) => return,
                        Err(CacheError::Busy) => {
                            std::thread::sleep(std::time::Duration::from_millis(2))
                        }
                        Err(e) => panic!("unexpected creation failure: {e}"),
                    }
                }
                panic!("cache remained busy");
            });
        }
    });
    let keys = (0..4).map(|i| format!("key{i}")).collect::<Vec<_>>();
    let result = CacheStore::new(root)
        .get("concurrent", "scope", &keys, NOW, 65536, false)
        .unwrap();
    assert!(result.results.iter().all(|item| item.status == "hit"));
}

#[test]
fn failed_first_operation_can_retry_new_cache() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let mut invalid = put("key", 1);
    invalid.fetched_at = "invalid".into();
    assert!(store.put("retry", "scope", &[invalid], NOW).is_err());
    store.put("retry", "scope", &[put("key", 2)], NOW).unwrap();
    let result = store
        .get("retry", "scope", &["key".into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(
        result.results[0].entry.as_ref().unwrap().payload,
        Some(json!({"value":2}))
    );
}

#[test]
fn revision_conflict_rolls_back_entire_delete_batch() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let inserted = store
        .put("example", "scope", &[put("a", 1), put("b", 2)], NOW)
        .unwrap();
    let revision = inserted.results[0].entry.as_ref().unwrap().revision.clone();
    let refs = [
        CacheReference {
            key: "a".into(),
            revision,
        },
        CacheReference {
            key: "b".into(),
            revision: "0".repeat(64),
        },
    ];
    assert!(matches!(
        store.delete("example", "scope", &refs, NOW),
        Err(CacheError::RevisionConflict(_))
    ));
    let result = store
        .get(
            "example",
            "scope",
            &["a".into(), "b".into()],
            NOW,
            65536,
            false,
        )
        .unwrap();
    assert!(result.results.iter().all(|r| r.status == "hit"));
}
#[test]
fn policy_expires_even_protected_entries() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let mut entry = put("a", 1);
    entry.protect_from_eviction = true;
    store.put("example", "scope", &[entry], NOW).unwrap();
    let stats = store
        .configure(
            "example",
            CachePolicy {
                ttl_seconds: 1,
                max_bytes: 10000,
            },
            NOW + 1000,
        )
        .unwrap();
    assert_eq!(stats.entry_count, 0);
    assert_eq!(stats.expired_count, 1);
}
#[test]
fn reserved_and_foreign_stores_are_refused() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    assert!(store.keys("new", "scope", 1000).unwrap().is_empty());
    assert!(store.keys("x-gateway-test", "scope", 1000).is_err());
    assert!(!tmp.path().join("x-gateway-test.cache.sqlite").exists());
    assert!(matches!(
        store.prune("x-gateway-test", NOW),
        Err(CacheError::Invalid(_))
    ));
    assert!(matches!(
        store.prune("x-plugin-test", NOW),
        Err(CacheError::Invalid(_))
    ));
    let path = tmp.path().join("foreign.cache.sqlite");
    let db = rusqlite::Connection::open(path).unwrap();
    db.execute("CREATE TABLE valuable(id INTEGER)", []).unwrap();
    drop(db);
    assert!(matches!(
        store.keys("foreign", "scope", 1000),
        Err(CacheError::ForeignDatabase)
    ));
    assert!(matches!(
        store.prune("foreign", NOW),
        Err(CacheError::ForeignDatabase)
    ));
}

#[cfg(unix)]
#[test]
fn preexisting_empty_cache_file_is_not_replaced_or_initialized() {
    use std::os::unix::fs::MetadataExt;

    let tmp = private_tempdir();
    let path = tmp.path().join("empty.cache.sqlite");
    std::fs::write(&path, []).unwrap();
    let before = std::fs::metadata(&path).unwrap();
    let store = CacheStore::new(tmp.path());
    assert!(matches!(
        store.put("empty", "scope", &[put("key", 1)], NOW),
        Err(CacheError::ForeignDatabase)
    ));
    let after = std::fs::metadata(&path).unwrap();
    assert_eq!((before.dev(), before.ino()), (after.dev(), after.ino()));
    assert!(std::fs::read(path).unwrap().is_empty());
}

#[test]
fn reconcile_checks_revisions_before_releasing_protection() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let mut a = put("a", 1);
    a.protect_from_eviction = true;
    store
        .put("example", "scope", &[a, put("b", 2)], NOW)
        .unwrap();
    assert!(matches!(
        store.reconcile(
            "example",
            "scope",
            &json!([{"key":"b","revision":"0".repeat(64)}]),
            NOW
        ),
        Err(CacheError::RevisionConflict(_))
    ));
    let hit = store
        .get("example", "scope", &["a".into()], NOW, 65536, false)
        .unwrap();
    assert!(hit.results[0].entry.as_ref().unwrap().protect_from_eviction);
}

#[test]
fn lru_evicts_unprotected_entries_and_keeps_new_batch() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .configure(
            "cache",
            CachePolicy {
                ttl_seconds: 86400,
                max_bytes: 1100,
            },
            NOW,
        )
        .unwrap();
    let mut a = put("a", 1);
    a.protect_from_eviction = true;
    store.put("cache", "s", &[a, put("b", 2)], NOW).unwrap();
    let result = store.put("cache", "s", &[put("c", 3)], NOW).unwrap();
    assert_eq!(result.stats.evicted_count, 1);
    let got = store
        .get(
            "cache",
            "s",
            &["a".into(), "b".into(), "c".into()],
            NOW,
            65536,
            false,
        )
        .unwrap();
    assert_eq!(
        got.results
            .iter()
            .map(|r| r.status.as_str())
            .collect::<Vec<_>>(),
        ["hit", "miss", "hit"]
    );
}
#[test]
fn retained_references_and_skipped_newer_are_atomic() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let original = store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    let revision = original.results[0].entry.as_ref().unwrap().revision.clone();
    let mut older = put("a", 0);
    older.fetched_at = "2023-11-14T22:13:19.000Z".into();
    let result = store
        .put_with_options(
            "cache",
            "s",
            &[older],
            NOW,
            Some(&json!([{"key":"a","revision":revision}])),
            true,
        )
        .unwrap();
    assert_eq!(result.results[0].status, "skipped");
    assert!(
        store
            .get("cache", "s", &["a".into()], NOW, 65536, false)
            .unwrap()
            .results[0]
            .entry
            .as_ref()
            .unwrap()
            .protect_from_eviction
    );
}
#[test]
fn maintenance_skips_missing_and_reserved_missing_ids() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    let result = store
        .maintain(
            &["cache".into(), "missing".into()],
            NOW + 86_400_000,
            std::time::Duration::from_secs(1),
        )
        .unwrap();
    assert_eq!(result.cache_count, 1);
    assert_eq!(result.skipped_cache_count, 1);
    assert_eq!(result.expired_entry_count, 1);
    assert!(!tmp.path().join("missing.cache.sqlite").exists());
    let reserved = store
        .maintain(
            &["x-gateway-test".into()],
            NOW,
            std::time::Duration::from_secs(1),
        )
        .unwrap();
    assert_eq!(reserved.cache_count, 0);
    assert_eq!(reserved.skipped_cache_count, 1);
    assert!(!tmp.path().join("x-gateway-test.cache.sqlite").exists());
}
#[test]
fn oversized_read_rolls_back_access_updates() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    assert!(matches!(
        store.get("cache", "s", &["a".into()], NOW, 1, true),
        Err(CacheError::Oversized)
    ));
    assert_eq!(
        store
            .get("cache", "s", &["a".into()], NOW, 65536, false)
            .unwrap()
            .results[0]
            .status,
        "hit"
    );
}

#[test]
fn migrates_legacy_version_one_database() {
    let tmp = private_tempdir();
    let db = rusqlite::Connection::open(tmp.path().join("legacy.cache.sqlite")).unwrap();
    db.execute_batch("PRAGMA application_id=1380533064; PRAGMA user_version=1; CREATE TABLE cache_policy(id INTEGER PRIMARY KEY,ttl_seconds INTEGER NOT NULL,max_bytes INTEGER NOT NULL,sequence INTEGER NOT NULL); INSERT INTO cache_policy VALUES(1,86400,10000,1); CREATE TABLE cache_entries(scope TEXT NOT NULL,key TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,PRIMARY KEY(scope,key));").unwrap();
    db.execute(
        "INSERT INTO cache_entries VALUES('s','a','42',?1,?2,514,1)",
        rusqlite::params![NOW, "a".repeat(64)],
    )
    .unwrap();
    drop(db);
    let store = CacheStore::new(tmp.path());
    let got = store
        .get("legacy", "s", &["a".into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(
        got.results[0].entry.as_ref().unwrap().payload,
        Some(json!(42))
    );
    assert_eq!(got.stats.policy.max_bytes, 10000);
    assert!(!got.results[0].entry.as_ref().unwrap().protect_from_eviction);
}

#[test]
fn maintenance_obeys_injected_deadline() {
    use std::time::Duration;
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("a", "s", &[put("x", 1)], NOW).unwrap();
    store.put("b", "s", &[put("x", 1)], NOW).unwrap();
    let mut ticks = [0, 0, 2].into_iter();
    let summary = store
        .maintain_with_clock(
            &["a".into(), "b".into()],
            NOW + 86_400_000,
            Duration::from_secs(1),
            || Duration::from_secs(ticks.next().unwrap()),
        )
        .unwrap();
    assert_eq!(summary.cache_count, 1);
    assert_eq!(summary.deferred_cache_count, 1);
    assert_eq!(summary.expired_entry_count, 1);
}

#[test]
fn corrupt_byte_count_cannot_bypass_read_budget() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    let db = rusqlite::Connection::open(tmp.path().join("cache.cache.sqlite")).unwrap();
    let payload = serde_json::to_string(&"x".repeat(4096)).unwrap();
    db.execute(
        "UPDATE cache_entries SET payload_json=?1,byte_count=1 WHERE scope='s' AND key='a'",
        [&payload],
    )
    .unwrap();
    drop(db);
    assert!(matches!(
        store.get("cache", "s", &["a".into()], NOW, 1024, false),
        Err(CacheError::Oversized)
    ));
}

#[cfg(unix)]
#[test]
fn owned_existing_file_permissions_are_restricted_without_changing_foreign_file() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("owned", "s", &[put("a", 1)], NOW).unwrap();
    let owned = tmp.path().join("owned.cache.sqlite");
    std::fs::set_permissions(&owned, std::fs::Permissions::from_mode(0o644)).unwrap();
    store.prune("owned", NOW).unwrap();
    assert_eq!(
        std::fs::metadata(&owned).unwrap().permissions().mode() & 0o777,
        0o600
    );

    let foreign = tmp.path().join("foreign.cache.sqlite");
    let db = rusqlite::Connection::open(&foreign).unwrap();
    db.execute("CREATE TABLE valuable(id INTEGER)", []).unwrap();
    drop(db);
    std::fs::set_permissions(&foreign, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        store.prune("foreign", NOW),
        Err(CacheError::ForeignDatabase)
    ));
    assert_eq!(
        std::fs::metadata(&foreign).unwrap().permissions().mode() & 0o777,
        0o644
    );
}

#[test]
fn reopened_equivalent_unicode_keys_and_conflict_are_atomic() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let inserted = store
        .put("unicode", "scope", &[put("é", 1), put("أ", 2)], NOW)
        .unwrap();
    let revision = inserted.results[0].entry.as_ref().unwrap().revision.clone();
    drop(store);
    let reopened = CacheStore::new(tmp.path());
    let keys = vec!["e\u{301}".into(), "ا\u{654}".into()];
    let hits = reopened
        .get("unicode", "scope", &keys, NOW, 65536, false)
        .unwrap();
    assert!(hits.results.iter().all(|row| row.status == "hit"));
    assert!(
        reopened
            .put("unicode", "scope", &[put("é", 1), put("e\u{301}", 2)], NOW)
            .is_err()
    );
    let refs = [
        CacheReference {
            key: keys[0].clone(),
            revision,
        },
        CacheReference {
            key: keys[1].clone(),
            revision: "0".repeat(64),
        },
    ];
    assert!(matches!(
        reopened.delete("unicode", "scope", &refs, NOW),
        Err(CacheError::RevisionConflict(_))
    ));
    assert!(
        reopened
            .get("unicode", "scope", &keys, NOW, 65536, false)
            .unwrap()
            .results
            .iter()
            .all(|row| row.status == "hit")
    );
    assert!(
        reopened
            .put("unicode", "scope", &[put("\u{200b}key", 3)], NOW)
            .is_err()
    );
}

#[test]
fn revision_matches_swift_json_encoder_golden() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let mut entry = put("é/\"", 1);
    entry.fetched_at = "2023-11-15T07:13:20+09:00".into();
    entry.payload = json!({"line":"x\n/y\u{1}"});
    let result = store.put("golden", "scope", &[entry], NOW).unwrap();
    assert_eq!(
        result.results[0].entry.as_ref().unwrap().revision,
        "8265d0f3c9646c182a5012d7f60ea478b359debcca49a83592a6ca02d26cb8ea"
    );
}

#[test]
fn maintenance_rejects_foreign_replacement_after_initial_inspection() {
    use std::time::Duration;

    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    let path = tmp.path().join("cache.cache.sqlite");
    let original = tmp.path().join("original.sqlite");
    let replacement = tmp.path().join("replacement.sqlite");
    let foreign = rusqlite::Connection::open(&replacement).unwrap();
    foreign
        .execute("CREATE TABLE valuable(id INTEGER)", [])
        .unwrap();
    drop(foreign);
    let original_bytes = std::fs::read(&path).unwrap();
    let foreign_bytes = std::fs::read(&replacement).unwrap();
    let mut calls = 0;
    let result = store
        .maintain_with_clock(&["cache".into()], NOW, Duration::from_secs(1), || {
            calls += 1;
            if calls == 2 {
                std::fs::rename(&path, &original).unwrap();
                std::fs::rename(&replacement, &path).unwrap();
            }
            Duration::ZERO
        })
        .unwrap();
    assert_eq!(result.cache_count, 0);
    assert_eq!(result.skipped_cache_count + result.failed_cache_count, 1);
    assert_eq!(std::fs::read(&path).unwrap(), foreign_bytes);
    assert_eq!(std::fs::read(&original).unwrap(), original_bytes);
}

#[cfg(unix)]
#[test]
fn maintenance_rejects_sidecar_replacement_after_initial_inspection() {
    use std::os::unix::fs::symlink;
    use std::time::Duration;

    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("cache", "s", &[put("a", 1)], NOW).unwrap();
    let path = tmp.path().join("cache.cache.sqlite");
    let journal = tmp.path().join("cache.cache.sqlite-journal");
    let displaced_journal = tmp.path().join("displaced-journal");
    let target = tmp.path().join("foreign-sidecar");
    std::fs::write(&target, b"foreign sidecar").unwrap();
    let original_bytes = std::fs::read(&path).unwrap();
    let mut calls = 0;
    let result = store
        .maintain_with_clock(&["cache".into()], NOW, Duration::from_secs(1), || {
            calls += 1;
            if calls == 2 {
                std::fs::rename(&journal, &displaced_journal).unwrap();
                symlink(&target, &journal).unwrap();
            }
            Duration::ZERO
        })
        .unwrap();
    assert_eq!(result.cache_count, 0);
    assert_eq!(result.skipped_cache_count + result.failed_cache_count, 1);
    assert_eq!(std::fs::read(&path).unwrap(), original_bytes);
    assert_eq!(std::fs::read(&target).unwrap(), b"foreign sidecar");
    assert!(std::fs::read(&displaced_journal).unwrap().is_empty());
    assert!(
        std::fs::symlink_metadata(&journal)
            .unwrap()
            .file_type()
            .is_symlink()
    );
}

#[cfg(unix)]
#[test]
fn cache_writer_contention_child() {
    let Some(root) = std::env::var_os("NOKO_CACHE_CONTENTION_CHILD") else {
        return;
    };
    let store = CacheStore::new(std::path::PathBuf::from(root));
    let error = store
        .put("locked", "scope", &[put("second", 2)], NOW)
        .unwrap_err();
    match std::env::var("NOKO_CACHE_CONTENTION_KIND")
        .unwrap()
        .as_str()
    {
        "coordinator" => assert!(matches!(error, CacheError::Busy), "{error:?}"),
        "sqlite" => assert!(
            matches!(
                error,
                CacheError::Busy
                    | CacheError::Sqlite(rusqlite::Error::SqliteFailure(
                        rusqlite::ffi::Error {
                            code: rusqlite::ErrorCode::DatabaseBusy
                                | rusqlite::ErrorCode::DatabaseLocked,
                            ..
                        },
                        _
                    ))
            ),
            "{error:?}"
        ),
        _ => panic!("unexpected contention kind"),
    }
}

#[cfg(unix)]
#[test]
fn cache_reopen_respects_coordinator_and_sqlite_writer_contention() {
    use noko_flock::{LockFile, LockMode};
    use std::process::Command;

    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("locked", "scope", &[put("first", 1)], NOW)
        .unwrap();
    let path = tmp.path().join("locked.cache.sqlite");
    let before = std::fs::read(&path).unwrap();
    let run_child = |kind: &str| {
        let status = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "cache_writer_contention_child", "--nocapture"])
            .env("NOKO_CACHE_CONTENTION_CHILD", tmp.path())
            .env("NOKO_CACHE_CONTENTION_KIND", kind)
            .status()
            .unwrap();
        assert!(status.success());
    };
    let coordinator = LockFile::open(&tmp.path().join(".cache-open.lock")).unwrap();
    assert!(coordinator.try_lock(LockMode::Exclusive).unwrap());
    run_child("coordinator");
    coordinator.unlock().unwrap();
    let writer = rusqlite::Connection::open(&path).unwrap();
    writer.execute_batch("BEGIN IMMEDIATE").unwrap();
    run_child("sqlite");
    writer.execute_batch("ROLLBACK").unwrap();
    drop(writer);
    assert_eq!(std::fs::read(&path).unwrap(), before);
    store
        .put("locked", "scope", &[put("second", 2)], NOW)
        .unwrap();
}

#[cfg(unix)]
#[test]
fn clean_wal_cache_reopens_for_write_and_returns_to_delete() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("wal", "scope", &[put("old", 1)], NOW).unwrap();
    let path = tmp.path().join("wal.cache.sqlite");
    let conn = rusqlite::Connection::open(&path).unwrap();
    let mode: String = conn
        .query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))
        .unwrap();
    assert_eq!(mode.to_lowercase(), "wal");
    drop(conn);
    assert!(!tmp.path().join("wal.cache.sqlite-wal").exists());
    assert!(!tmp.path().join("wal.cache.sqlite-shm").exists());
    store.put("wal", "scope", &[put("new", 2)], NOW).unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    let mode: String = conn
        .query_row("PRAGMA journal_mode", [], |r| r.get(0))
        .unwrap();
    assert_eq!(mode.to_lowercase(), "delete");
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM cache_entries WHERE key IN ('old','new')",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 2);
}

#[cfg(unix)]
#[test]
fn committed_nonempty_wal_cache_reopens_without_losing_rows() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("walframes", "scope", &[put("old", 1)], NOW)
        .unwrap();
    let path = tmp.path().join("walframes.cache.sqlite");
    let wal = tmp.path().join("walframes.cache.sqlite-wal");
    let shm = tmp.path().join("walframes.cache.sqlite-shm");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        .unwrap();
    let main_before_frames = std::fs::read(&path).unwrap();
    conn.execute("INSERT INTO cache_entries SELECT scope, 'wal-row', payload_json, fetched_ms, revision, byte_count, access_seq, protected FROM cache_entries WHERE key='old'", []).unwrap();
    let wal_bytes = std::fs::read(&wal).unwrap();
    assert!(!wal_bytes.is_empty());
    let shm_bytes = std::fs::read(&shm).unwrap();
    drop(conn);
    std::fs::write(&path, main_before_frames).unwrap();
    std::fs::write(&wal, wal_bytes).unwrap();
    std::fs::write(&shm, shm_bytes).unwrap();
    for sidecar in [&wal, &shm] {
        std::fs::set_permissions(sidecar, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    store
        .put("walframes", "scope", &[put("new", 2)], NOW)
        .unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM cache_entries WHERE key IN ('old','wal-row','new')",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 3);
}

#[cfg(unix)]
#[test]
fn empty_rollback_journal_cache_reopens_for_write() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("emptyjournal", "scope", &[put("old", 1)], NOW)
        .unwrap();
    let path = tmp.path().join("emptyjournal.cache.sqlite");
    let journal = tmp.path().join("emptyjournal.cache.sqlite-journal");
    std::fs::write(&journal, []).unwrap();
    std::fs::set_permissions(&journal, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(std::fs::metadata(&journal).unwrap().len(), 0);
    store
        .put("emptyjournal", "scope", &[put("new", 2)], NOW)
        .unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM cache_entries WHERE key IN ('old','new')",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 2);
}

#[cfg(unix)]
#[test]
fn hot_journal_is_refused_without_mutating_live_files() {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store.put("hot", "scope", &[put("old", 1)], NOW).unwrap();
    let path = tmp.path().join("hot.cache.sqlite");
    let journal = tmp.path().join("hot.cache.sqlite-journal");
    let main = std::fs::read(&path).unwrap();
    let page_size = 4096_usize;
    assert_eq!(main.len() % page_size, 0);
    let mut bytes = vec![0_u8; 512];
    bytes[..8].copy_from_slice(&[0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]);
    bytes[8..12].copy_from_slice(&1_u32.to_be_bytes());
    bytes[16..20].copy_from_slice(&u32::try_from(main.len() / page_size).unwrap().to_be_bytes());
    bytes[20..24].copy_from_slice(&512_u32.to_be_bytes());
    bytes[24..28].copy_from_slice(&4096_u32.to_be_bytes());
    let page = &main[..page_size];
    let checksum = (0..page_size - 200)
        .rev()
        .step_by(200)
        .fold(0_u32, |sum, offset| {
            sum.wrapping_add(u32::from(page[offset]))
        });
    bytes.extend_from_slice(&1_u32.to_be_bytes());
    bytes.extend_from_slice(page);
    bytes.extend_from_slice(&checksum.to_be_bytes());
    std::fs::write(&journal, &bytes).unwrap();
    std::fs::set_permissions(&journal, std::fs::Permissions::from_mode(0o600)).unwrap();
    let control = tmp.path().join("control");
    let control_journal = tmp.path().join("control-journal");
    std::fs::write(&control, &main).unwrap();
    std::fs::write(&control_journal, &bytes).unwrap();
    let control_db = rusqlite::Connection::open(&control).unwrap();
    control_db
        .execute_batch("CREATE TEMP TABLE probe(a INT)")
        .unwrap();
    assert!(!control_journal.exists(), "control must recover journal");
    drop(control_db);
    let main_meta = std::fs::metadata(&path).unwrap();
    let journal_meta = std::fs::metadata(&journal).unwrap();
    assert!(store.put("hot", "scope", &[put("new", 2)], NOW).is_err());
    let main_after = std::fs::metadata(&path).unwrap();
    let journal_after = std::fs::metadata(&journal).unwrap();
    assert_eq!(
        (main_meta.dev(), main_meta.ino()),
        (main_after.dev(), main_after.ino())
    );
    assert_eq!(
        (journal_meta.dev(), journal_meta.ino()),
        (journal_after.dev(), journal_after.ino())
    );
    assert_eq!(std::fs::read(&path).unwrap(), main);
    assert_eq!(std::fs::read(&journal).unwrap(), bytes);
}
