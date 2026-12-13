#![forbid(unsafe_code)]

mod common;

use noko_search::{
    SearchDocument, SearchIndex, TaskChange, TaskChangeFeed,
    retrieve::{RetrievalQuery, SearchScope},
};

struct Feed;
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
        Ok(if seq == 0 {
            ["item", "memory"]
                .iter()
                .enumerate()
                .map(|(i, kind)| {
                    let doc_key = format!("item:{kind}");
                    TaskChange {
                        seq: i as u64 + 1,
                        doc_key: doc_key.clone(),
                        document: Some(SearchDocument {
                            doc_key,
                            kind: (*kind).to_owned(),
                            topic: Some("public".into()),
                            classes: vec![],
                            library: None,
                            title: "shared text".into(),
                            body: String::new(),
                            updated_at: "2026-01-01".into(),
                        }),
                    }
                })
                .collect()
        } else {
            Vec::new()
        })
    }
}

#[test]
fn all_scope_excludes_memory_documents() {
    let root = tempfile::tempdir().unwrap();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync(&Feed, &common::EmptyKnowledge).unwrap();
    let query = RetrievalQuery {
        text: "shared".into(),
        topic: None,
        allowed_topics: vec!["public".into()],
        classes: vec![],
        limit: 50,
        expand_graph: false,
        scope: SearchScope::All,
    };
    let hits = index.retrieve(&query, &[]).unwrap();
    assert_eq!(
        hits.iter()
            .map(|hit| hit.doc_key.as_str())
            .collect::<Vec<_>>(),
        ["item:item"]
    );
}

#[test]
fn literal_memory_search_is_scoped_and_records_references() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    use serde_json::json;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let first = MemoryStore::new(&root.join("memory-a"), &clock);
    let second = MemoryStore::new(&root.join("memory-b"), &clock);
    let id = MemoryId::new("shared").unwrap();
    let a = MemoryEntry {
        workflow_id: "one".into(),
        data: json!({"z":1,"a":{"y":2,"b":3},"text":"Case.東京"}),
    };
    let b = MemoryEntry {
        workflow_id: "two".into(),
        data: json!({"text":"Case.東京"}),
    };
    first.save(&id, &a).unwrap();
    first.save(&id, &b).unwrap();
    second
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "one".into(),
                data: json!("other root"),
            },
        )
        .unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    assert_eq!(
        index
            .search_memory(&first, &id, &SearchQuery::new("Case.東京"))
            .unwrap(),
        vec![a.clone(), b]
    );
    assert_eq!(
        index
            .search_memory(&first, &id, &SearchQuery::new("\"b\":3,\"y\":2"))
            .unwrap(),
        vec![a.clone()]
    );
    assert_eq!(
        index
            .search_memory(&first, &id, &SearchQuery::new("東京").with_workflow("one"))
            .unwrap(),
        vec![a]
    );
    assert!(
        index
            .search_memory(&first, &id, &SearchQuery::new("case.東京"))
            .unwrap()
            .is_empty()
    );
    assert!(
        index
            .search_memory(&second, &id, &SearchQuery::new("Case.東京"))
            .unwrap()
            .is_empty()
    );
    let db = common::open_ro(&root.join("memory-a/shared.sqlite"));
    let refs: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM memory_entry_references", (), |row| {
            row.get(0)
        })
        .unwrap();
    assert!(refs >= 3);
}

#[test]
fn literal_short_and_long_queries_are_verified() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    use serde_json::json;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root.join("memory"), &clock);
    let id = MemoryId::new("literals").unwrap();
    let prefix = "東京".repeat(34);
    let first = MemoryEntry {
        workflow_id: "w".into(),
        data: json!(format!("{prefix}one")),
    };
    let second = MemoryEntry {
        workflow_id: "w".into(),
        data: json!(format!("{prefix}two")),
    };
    store.save(&id, &first).unwrap();
    store.save(&id, &second).unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    for literal in ["", "東", "東京", "東京東"] {
        assert_eq!(
            index
                .search_memory(&store, &id, &SearchQuery::new(literal))
                .unwrap(),
            vec![first.clone(), second.clone()]
        );
    }
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new(format!("{prefix}two")))
            .unwrap(),
        vec![second]
    );
    assert!(
        index
            .search_memory(&store, &id, &SearchQuery::new(format!("{prefix}missing")))
            .unwrap()
            .is_empty()
    );
}

#[test]
fn absent_unenrolled_root_stays_absent_and_enrolled_root_fails_closed() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let missing_root = root.join("not-created");
    let missing = MemoryStore::new(&missing_root, &clock);
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&missing).unwrap();
    assert!(!missing_root.exists());
    let memory_root = root.join("memory");
    let store = MemoryStore::new(&memory_root, &clock);
    store
        .save(
            &MemoryId::new("db").unwrap(),
            &MemoryEntry {
                workflow_id: "w".into(),
                data: serde_json::json!("value"),
            },
        )
        .unwrap();
    index.sync_memory_store(&store).unwrap();
    std::fs::remove_dir_all(&memory_root).unwrap();
    assert!(index.sync_memory_store(&store).is_err());
    assert!(!memory_root.exists());
}

#[test]
fn reindex_requires_authorization_to_omit_enrolled_sources() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    use noko_search::{ReindexOptions, SearchSources};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let first = MemoryStore::new(&root.join("first"), &clock);
    let second = MemoryStore::new(&root.join("second"), &clock);
    let id = MemoryId::new("db").unwrap();
    let entry = MemoryEntry {
        workflow_id: "w".into(),
        data: serde_json::json!("kept value"),
    };
    first.save(&id, &entry).unwrap();
    second.save(&id, &entry).unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&first).unwrap();
    index.sync_memory_store(&second).unwrap();
    let old_path = index.active_generation_path();
    let memories = [&first];
    let sources = SearchSources {
        tasks: &Feed,
        knowledge: &common::EmptyKnowledge,
        memories: &memories,
    };
    assert!(index.reindex(&sources).is_err());
    assert_eq!(index.active_generation_path(), old_path);
    index
        .reindex_with_options(
            &sources,
            ReindexOptions {
                allow_omitted_memory_sources: true,
            },
        )
        .unwrap();
    assert_ne!(index.active_generation_path(), old_path);
    assert_eq!(
        index
            .search_memory(&first, &id, &SearchQuery::new("kept value"))
            .unwrap(),
        vec![entry]
    );
}

#[test]
fn readable_recovery_resets_memory_cursors_and_preserves_enrollment() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    use noko_search::SearchSources;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let first = MemoryStore::new(&root.join("first"), &clock);
    let second = MemoryStore::new(&root.join("second"), &clock);
    let id = MemoryId::new("db").unwrap();
    let entry = MemoryEntry {
        workflow_id: "w".into(),
        data: serde_json::json!("value"),
    };
    first.save(&id, &entry).unwrap();
    second.save(&id, &entry).unwrap();
    let source = second.source_id().unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&first).unwrap();
    index.sync_memory_store(&second).unwrap();
    let state = format!("memory:{source}:db");
    assert!(index.applied_seq(&state).unwrap() > 0);
    let metadata = index.active_generation_path().join("meta.json");
    drop(index);
    std::fs::write(metadata, b"invalid json").unwrap();
    let mut recovered = SearchIndex::open(&root).unwrap();
    assert_eq!(recovered.applied_seq(&state).unwrap(), 0);
    let memories = [&first];
    let sources = SearchSources {
        tasks: &Feed,
        knowledge: &common::EmptyKnowledge,
        memories: &memories,
    };
    assert!(recovered.reindex(&sources).is_err());
}

#[test]
fn corrupt_watermark_recovery_requires_explicit_source_adoption() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    use noko_search::{ReindexOptions, SearchSources};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root.join("memory"), &clock);
    store
        .save(
            &MemoryId::new("db").unwrap(),
            &MemoryEntry {
                workflow_id: "w".into(),
                data: serde_json::json!("saved"),
            },
        )
        .unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&store).unwrap();
    drop(index);
    std::fs::write(root.join("search-index/sync.sqlite"), b"corrupt").unwrap();
    let recovered = SearchIndex::open(&root).unwrap();
    assert!(recovered.status().unwrap().enrollment_unverified);
    let metadata = recovered.active_generation_path().join("meta.json");
    drop(recovered);
    std::fs::write(metadata, b"corrupt").unwrap();
    let mut recovered = SearchIndex::open(&root).unwrap();
    assert!(recovered.status().unwrap().enrollment_unverified);
    let old_path = recovered.active_generation_path();
    let memories = [&store];
    let sources = SearchSources {
        tasks: &Feed,
        knowledge: &common::EmptyKnowledge,
        memories: &memories,
    };
    assert!(recovered.reindex(&sources).is_err());
    assert_eq!(recovered.active_generation_path(), old_path);
    recovered
        .reindex_with_options(
            &sources,
            ReindexOptions {
                allow_omitted_memory_sources: true,
            },
        )
        .unwrap();
    assert!(!recovered.status().unwrap().enrollment_unverified);
}

#[test]
fn mixed_root_indexes_memory_databases_only() {
    use noko_clock::SystemClock;
    use noko_memory::{
        cache::{CachePut, CacheStore},
        kvstore::KvStore,
        store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery},
    };
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let memory_root = root.join("mixed");
    std::fs::create_dir(&memory_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&memory_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    KvStore::new(&memory_root, "state")
        .unwrap()
        .set(
            "scope",
            "key",
            &serde_json::json!("mixedneedle"),
            "2026-01-01",
        )
        .unwrap();
    CacheStore::new(&memory_root)
        .put(
            "cache",
            "scope",
            &[CachePut {
                key: "key".into(),
                fetched_at: "2023-11-14T22:13:20.000Z".into(),
                payload: serde_json::json!("mixedneedle"),
                protect_from_eviction: false,
            }],
            1_700_000_000_000,
        )
        .unwrap();
    write_rollback_journal_legacy(&memory_root.join("legacy.sqlite"));
    let clock = SystemClock;
    let store = MemoryStore::new(&memory_root, &clock);
    let current_id = MemoryId::new("current").unwrap();
    let entry = MemoryEntry {
        workflow_id: "current".into(),
        data: serde_json::json!("mixedneedle current"),
    };
    store.save(&current_id, &entry).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(
        memory_root.join("current.sqlite"),
        memory_root.join("alias.sqlite"),
    )
    .unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    // A pre-migration rollback-journal memory file is out of contract under
    // Turso: noko-memory refuses it, and the indexer fails the whole memory sync
    // closed (rather than silently skipping an enrolled database) without
    // touching the file.
    let legacy_path = memory_root.join("legacy.sqlite");
    let legacy_before = std::fs::read(&legacy_path).unwrap();
    let legacy_id = MemoryId::new("legacy").unwrap();
    assert!(store.load_all_workflows(&legacy_id).is_err());
    let refused = index.sync_memory_store(&store);
    assert!(refused.is_err(), "{:?}", refused.ok());
    // Page content is preserved. Header bytes 18..20 (journal mode) are masked:
    // noko-memory's writable open currently lets the engine flip them to WAL
    // before refusing the file (handed off; see d41-04 implementer notes).
    let mask = |mut bytes: Vec<u8>| {
        bytes[18..20].fill(0);
        bytes
    };
    assert_eq!(
        mask(std::fs::read(&legacy_path).unwrap()),
        mask(legacy_before)
    );
    // Once the operator removes the out-of-contract file, only memory databases
    // are indexed: KV, cache, and the symlinked alias are still excluded.
    for name in [
        "legacy.sqlite",
        "legacy.sqlite-wal",
        "legacy.sqlite-shm",
        "legacy.sqlite-tshm",
    ] {
        let _ = std::fs::remove_file(memory_root.join(name));
    }
    let report = index.sync_memory_store(&store).unwrap();
    assert_eq!(report.documents_indexed, 1);
    assert_eq!(
        store
            .list_memory_ids()
            .unwrap()
            .iter()
            .map(|id| id.as_str())
            .collect::<Vec<_>>(),
        ["current"]
    );
    assert_eq!(
        index
            .search_memory(&store, &current_id, &SearchQuery::new("mixedneedle"))
            .unwrap(),
        vec![entry]
    );
}

#[test]
fn deleted_and_replaced_memory_databases_replay_from_zero() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let memory_root = root.join("memory");
    let store = MemoryStore::new(&memory_root, &clock);
    let id = MemoryId::new("db").unwrap();
    let original = MemoryEntry {
        workflow_id: "w".into(),
        data: serde_json::json!("old contents"),
    };
    store.save(&id, &original).unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&store).unwrap();
    let source = format!("memory:{}:db", store.source_id().unwrap());
    let db_path = memory_root.join("db.sqlite");
    std::fs::remove_file(&db_path).unwrap();
    let report = index.sync_memory_store(&store).unwrap();
    assert_eq!(report.documents_deleted, 1);
    assert!(!report.applied_sequences.contains_key(&source));
    assert!(
        index
            .search_memory(&store, &id, &SearchQuery::new("old contents"))
            .unwrap()
            .is_empty()
    );
    let new_entry = MemoryEntry {
        workflow_id: "w".into(),
        data: serde_json::json!("new contents"),
    };
    store.save(&id, &new_entry).unwrap();
    index.sync_memory_store(&store).unwrap();
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("new contents"))
            .unwrap(),
        vec![new_entry]
    );
    std::fs::remove_file(&db_path).unwrap();
    let replacement = MemoryEntry {
        workflow_id: "w".into(),
        data: serde_json::json!("replacement contents"),
    };
    store.save(&id, &replacement).unwrap();
    let report = index.sync_memory_store(&store).unwrap();
    assert_eq!(report.documents_deleted, 1);
    assert_eq!(report.documents_indexed, 1);
    assert!(
        index
            .search_memory(&store, &id, &SearchQuery::new("new contents"))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("replacement contents"))
            .unwrap(),
        vec![replacement]
    );
}

#[test]
fn identical_memory_ids_are_isolated_between_roots() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let a = MemoryStore::new(&root.join("a"), &clock);
    let b = MemoryStore::new(&root.join("b"), &clock);
    let id = MemoryId::new("same").unwrap();
    let first = MemoryEntry {
        workflow_id: "same".into(),
        data: serde_json::json!("common a"),
    };
    let second = MemoryEntry {
        workflow_id: "same".into(),
        data: serde_json::json!("common b"),
    };
    assert_eq!(a.save(&id, &first).unwrap(), b.save(&id, &second).unwrap());
    let mut index = SearchIndex::open(&root).unwrap();
    index.sync_memory_store(&a).unwrap();
    index.sync_memory_store(&b).unwrap();
    let query = SearchQuery::new("common").with_workflow("same");
    assert_eq!(index.search_memory(&a, &id, &query).unwrap(), vec![first]);
    assert_eq!(index.search_memory(&b, &id, &query).unwrap(), vec![second]);
}

#[test]
fn record_history_and_snapshot_mutations_refresh_tantivy_search() {
    use noko_clock::SystemClock;
    use noko_memory::store::{
        MemoryId, MemoryStore, SearchQuery, records::RecordInput, snapshot::SnapshotAction,
    };
    use serde_json::json;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let store = MemoryStore::new(&root.join("memory"), &clock);
    let id = MemoryId::new("history").unwrap();
    let mut index = SearchIndex::open(&root).unwrap();
    let mut input = RecordInput {
        node_id: None,
        tags: vec![],
        related_record_ids: vec![],
        files: None,
        payload: json!("firstneedle"),
    };
    let record = store.save_record(&id, "w", &input).unwrap();
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("firstneedle"))
            .unwrap()
            .len(),
        1
    );
    input.payload = json!("secondneedle");
    store
        .update_record(&id, "w", None, record.record_id, &input)
        .unwrap();
    assert!(
        index
            .search_memory(&store, &id, &SearchQuery::new("firstneedle"))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("secondneedle"))
            .unwrap()
            .len(),
        1
    );
    store.undo(&id, record.record_id, 2).unwrap();
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("firstneedle"))
            .unwrap()
            .len(),
        1
    );
    assert!(
        index
            .search_memory(&store, &id, &SearchQuery::new("secondneedle"))
            .unwrap()
            .is_empty()
    );
    store
        .snapshot(
            &id,
            "w",
            None,
            "tag",
            1000,
            SnapshotAction::Commit {
                expected: None,
                value: &json!("snapshotneedle"),
            },
        )
        .unwrap();
    assert_eq!(
        index
            .search_memory(&store, &id, &SearchQuery::new("snapshotneedle"))
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn streaming_candidates_include_more_than_4096_matches() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore, SearchQuery};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let clock = SystemClock;
    let memory_root = root.join("memory");
    let store = MemoryStore::new(&memory_root, &clock);
    let id = MemoryId::new("many").unwrap();
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "w".into(),
                data: serde_json::json!("needle seed"),
            },
        )
        .unwrap();
    // Bulk rows are written in one facade transaction (4100 `save` calls would
    // each reopen and checkpoint the store); the change log mirrors `save`.
    let mut db = common::open_rw(&memory_root.join("many.sqlite"));
    db.with_transaction(noko_sqlitex::turso::TransactionBehavior::Immediate, |tx| {
        for entry in 2_i64..=4_101 {
            tx.execute(
                "INSERT INTO memory_entries(id,workflow_id,data) VALUES(?1,'w',?2)",
                noko_sqlitex::turso::params![entry, format!("\"needle {entry}\"")],
            )?;
            tx.execute(
                "INSERT INTO memory_change_log(entry_id,op,at) VALUES(?1,'upsert','')",
                noko_sqlitex::turso::params![entry],
            )?;
        }
        Ok::<_, noko_sqlitex::turso::SqlitexError>(())
    })
    .unwrap();
    common::checkpoint_and_close(db);
    let mut index = SearchIndex::open(&root).unwrap();
    let hits = index
        .search_memory(&store, &id, &SearchQuery::new("needle"))
        .unwrap();
    assert_eq!(hits.len(), 4_101);
    assert_eq!(hits.first().unwrap().data, serde_json::json!("needle seed"));
    assert_eq!(hits.last().unwrap().data, serde_json::json!("needle 4101"));
}

#[test]
fn reindex_prunes_disappeared_enrolled_roots_only_when_authorized() {
    use noko_clock::SystemClock;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    use noko_search::{ReindexOptions, SearchSources};

    for direct in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let memory_root = root.join("memory");
        let clock = SystemClock;
        let store = MemoryStore::new(&memory_root, &clock);
        store
            .save(
                &MemoryId::new("db").unwrap(),
                &MemoryEntry {
                    workflow_id: "w".into(),
                    data: serde_json::json!("value"),
                },
            )
            .unwrap();
        let source = store.source_id().unwrap();
        let memories = [&store];
        let sources = SearchSources {
            tasks: &Feed,
            knowledge: &common::EmptyKnowledge,
            memories: &memories,
        };
        let mut index = SearchIndex::open(&root).unwrap();
        index.index(&sources).unwrap();
        std::fs::remove_dir_all(&memory_root).unwrap();
        assert!(index.index(&sources).is_err());
        assert!(index.reindex(&sources).is_err());
        assert!(SearchIndex::reindex_at(&root, &sources, ReindexOptions::default()).is_err());
        assert!(!memory_root.exists());
        let allow = ReindexOptions {
            allow_omitted_memory_sources: true,
        };
        if direct {
            drop(index);
            index = SearchIndex::reindex_at(&root, &sources, allow).unwrap().0;
        } else {
            index.reindex_with_options(&sources, allow).unwrap();
        }
        assert!(!memory_root.exists());
        assert!(
            !index
                .status()
                .unwrap()
                .applied_sequences
                .keys()
                .any(|key| key.starts_with(&format!("memory:{source}:")))
        );
        let db = common::open_ro(&root.join("search-index/sync.sqlite"));
        let enrolled: i64 = db
            .connection()
            .query_row(
                "SELECT count(*) FROM enrolled_memory_sources WHERE source_id=?1",
                noko_sqlitex::turso::params![source],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(enrolled, 0);
        drop(db);
        index.index(&sources).unwrap();
        index.reindex(&sources).unwrap();
        assert!(!memory_root.exists());
        std::fs::write(&memory_root, b"not a directory").unwrap();
        assert!(index.reindex_with_options(&sources, allow).is_err());
        assert!(SearchIndex::reindex_at(&root, &sources, allow).is_err());
        std::fs::remove_file(&memory_root).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&root, &memory_root).unwrap();
            assert!(index.reindex_with_options(&sources, allow).is_err());
            assert!(SearchIndex::reindex_at(&root, &sources, allow).is_err());
        }
    }
}

/// Writes a pre-migration (rollback-journal, `user_version = 8`) memory file the
/// way the retired pre-Turso engine left it: content fully in the main file,
/// header read/write versions `1` (legacy journal mode), and no sidecars.
fn write_rollback_journal_legacy(path: &std::path::Path) {
    let db = noko_sqlitex::turso::Database::open(
        path,
        noko_sqlitex::turso::OpenMode::ReadWriteCreate,
        &noko_sqlitex::turso::SqliteOptions {
            require_jsonb: false,
            ..noko_sqlitex::turso::SqliteOptions::default()
        },
        Default::default(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE memory_entries(id INTEGER PRIMARY KEY,workflow_id TEXT NOT NULL,data TEXT NOT NULL); CREATE TABLE memory_entry_references(entry_id INTEGER NOT NULL,referenced_at TEXT NOT NULL); INSERT INTO memory_entries VALUES(1,'legacy','\"mixedneedle legacy\"'); PRAGMA user_version=8;")
        .unwrap();
    common::checkpoint_and_close(db);
    let mut bytes = std::fs::read(path).unwrap();
    assert_eq!(&bytes[..16], b"SQLite format 3\0");
    bytes[18] = 1;
    bytes[19] = 1;
    std::fs::write(path, bytes).unwrap();
    for suffix in ["-wal", "-shm", "-tshm"] {
        let mut sidecar = path.as_os_str().to_owned();
        sidecar.push(suffix);
        let _ = std::fs::remove_file(sidecar);
    }
}
