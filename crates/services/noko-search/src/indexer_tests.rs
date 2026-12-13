#[path = "../tests/common/mod.rs"]
mod common;

struct Feed;

#[test]
fn reindex_and_reindex_at_reject_memory_root_swap_before_cutover() {
    use crate::reindex::ReindexFault;
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    for direct in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let memory_path = root.join("memory");
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&memory_path, &clock);
        let id = MemoryId::new("db").unwrap();
        store
            .save(
                &id,
                &MemoryEntry {
                    workflow_id: "wf".into(),
                    data: serde_json::json!("original"),
                },
            )
            .unwrap();
        let source_id = store.source_id().unwrap();
        let memories = [&store];
        let sources = SearchSources {
            tasks: &Feed,
            knowledge: &common::EmptyKnowledge,
            memories: &memories,
        };
        let mut index = SearchIndex::open(&root).unwrap();
        index.index(&sources).unwrap();
        let old = index.active_generation_path();
        let key = format!("memory:{source_id}:db");
        let sequence = index.applied_seq(&key).unwrap();
        let failed = if direct {
            SearchIndex::reindex_at_with_fault(
                &root,
                &analyzer::DefaultAnalyzerProvider,
                &sources,
                ReindexOptions::default(),
                ReindexFault::ReplaceMemoryRootBeforeCutover,
            )
            .is_err()
        } else {
            index
                .reindex_with_fault(
                    &sources,
                    ReindexOptions::default(),
                    ReindexFault::ReplaceMemoryRootBeforeCutover,
                )
                .is_err()
        };
        assert!(failed);
        assert_eq!(index.active_generation_path(), old);
        assert_eq!(index.applied_seq(&key).unwrap(), sequence);
        drop(index);
        let reopened = SearchIndex::open(&root).unwrap();
        assert_eq!(reopened.active_generation_path(), old);
        assert_eq!(reopened.applied_seq(&key).unwrap(), sequence);
    }
}
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> crate::Result<Vec<TaskChange>> {
        Ok(if seq == 0 {
            vec![TaskChange {
                seq: 1,
                doc_key: "item:1".into(),
                document: Some(SearchDocument {
                    doc_key: "item:1".into(),
                    kind: "item".into(),
                    topic: Some("alpha".into()),
                    classes: vec![],
                    library: None,
                    title: "Example".into(),
                    body: "Text".into(),
                    updated_at: "2026-01-01".into(),
                }),
            }]
        } else {
            vec![]
        })
    }
}
#[test]
fn watermark_advances_only_after_commit() {
    let root = tempfile::tempdir().unwrap();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(
        index
            .sync_with_commit(&Feed, &common::EmptyKnowledge, || Err(
                SearchError::Invalid("injected commit failure")
            ))
            .is_err()
    );
    assert_eq!(index.applied_seq("tasks").unwrap(), 0);
    index.sync(&Feed, &common::EmptyKnowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 1);
}

#[test]
fn reindex_faults_preserve_complete_generation_and_watermark() {
    use crate::reindex::ReindexFault;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    let mut index = SearchIndex::open(&path).unwrap();
    index.index(&sources).unwrap();
    let old = index.active_generation_path();
    for fault in [
        ReindexFault::BeforeTantivyCommit,
        ReindexFault::AfterTantivyCommitBeforeParentSync,
        ReindexFault::AfterParentSyncBeforeCutover,
    ] {
        assert!(
            index
                .reindex_with_fault(&sources, ReindexOptions::default(), fault)
                .is_err()
        );
        let reopened = SearchIndex::open(&path).unwrap();
        assert_eq!(reopened.active_generation_path(), old);
        assert_eq!(reopened.applied_seq("tasks").unwrap(), 1);
        assert_eq!(reopened.status().unwrap().document_count, 1);
    }
    assert!(
        index
            .reindex_with_fault(
                &sources,
                ReindexOptions::default(),
                ReindexFault::AfterCutoverBeforeCleanup
            )
            .is_err()
    );
    let reopened = SearchIndex::open(&path).unwrap();
    assert_ne!(reopened.active_generation_path(), old);
    assert_eq!(reopened.applied_seq("tasks").unwrap(), 1);
    assert_eq!(reopened.status().unwrap().document_count, 1);
}

#[test]
fn direct_reindex_fault_before_cutover_preserves_previous_generation() {
    use crate::reindex::ReindexFault;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    let mut index = SearchIndex::open(&path).unwrap();
    index.index(&sources).unwrap();
    let old = index.active_generation_path();
    drop(index);
    assert!(
        SearchIndex::reindex_at_with_fault(
            &path,
            &analyzer::DefaultAnalyzerProvider,
            &sources,
            ReindexOptions::default(),
            ReindexFault::AfterParentSyncBeforeCutover
        )
        .is_err()
    );
    let reopened = SearchIndex::open(&path).unwrap();
    assert_eq!(reopened.active_generation_path(), old);
    assert_eq!(reopened.applied_seq("tasks").unwrap(), 1);
    assert_eq!(reopened.status().unwrap().document_count, 1);
}

#[test]
fn direct_reindex_interruption_preserves_populated_v3_flat_index() {
    use crate::analyzer::AnalyzerProvider;
    use crate::reindex::ReindexFault;
    use tantivy::schema::{
        FacetOptions, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing, TextOptions,
    };
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let index_path = path.join("search-index");
    noko_fsafe::ensure_private_dir(&index_path, &noko_fsafe::PrivateDirOptions::default()).unwrap();
    let mut builder = Schema::builder();
    let key = builder.add_text_field("doc_key", STRING | STORED);
    let kind = builder.add_text_field("kind", STRING | STORED);
    let facets = FacetOptions::default().set_stored();
    builder.add_facet_field("topic", facets.clone());
    builder.add_facet_field("class", facets.clone());
    builder.add_facet_field("library", facets);
    let text = TextOptions::default().set_stored().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("noko_text")
            .set_index_option(IndexRecordOption::WithFreqsAndPositions),
    );
    builder.add_text_field("title", text.clone());
    builder.add_text_field("body", text);
    builder.add_text_field("updated_at", STRING | STORED);
    let old = tantivy::Index::create_in_dir(&index_path, builder.build()).unwrap();
    old.tokenizers().register("noko_text", analyzer::analyzer());
    let mut writer: tantivy::IndexWriter<tantivy::TantivyDocument> =
        old.writer(50_000_000).unwrap();
    let mut document = tantivy::TantivyDocument::default();
    document.add_text(key, "item:legacy");
    document.add_text(kind, "item");
    writer.add_document(document).unwrap();
    writer.commit().unwrap();
    drop(writer);
    drop(old);
    let provider = analyzer::DefaultAnalyzerProvider;
    let mut watermark = crate::watermark::Watermark::open(&index_path.join("sync.sqlite")).unwrap();
    watermark
        .set_many(&[("tasks", 7), ("knowledge", 0)], 3, provider.identity())
        .unwrap();
    drop(watermark);
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    assert!(
        SearchIndex::reindex_at_with_fault(
            &path,
            &provider,
            &sources,
            ReindexOptions::default(),
            ReindexFault::AfterParentSyncBeforeCutover
        )
        .is_err()
    );
    let old = tantivy::Index::open_in_dir(&index_path).unwrap();
    assert_eq!(old.reader().unwrap().searcher().num_docs(), 1);
    drop(old);
    let db = noko_sqlitex::turso::Database::open(
        &index_path.join("sync.sqlite"),
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions {
            require_jsonb: false,
            ..noko_sqlitex::turso::SqliteOptions::read_only_default()
        },
        Default::default(),
    )
    .unwrap();
    let seq: i64 = db
        .connection()
        .query_row(
            "SELECT applied_seq FROM sync_state WHERE source='tasks'",
            (),
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(seq, 7);
    drop(db);
    let (new, _) = SearchIndex::reindex_at(&path, &sources, ReindexOptions::default()).unwrap();
    assert_eq!(new.applied_seq("tasks").unwrap(), 1);
    assert_eq!(new.status().unwrap().document_count, 1);
    assert!(!index_path.join("meta.json").exists());
}

#[test]
fn paused_staging_serializes_alternate_analyzer_recovery() {
    use std::sync::{Arc, Barrier, mpsc};
    use std::time::Duration;
    struct Alternate;
    impl analyzer::AnalyzerProvider for Alternate {
        fn identity(&self) -> &str {
            "alternate-test"
        }
        fn analyzer(&self) -> tantivy::tokenizer::TextAnalyzer {
            analyzer::analyzer()
        }
    }
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let index = SearchIndex::open(&path).unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let resume = Arc::clone(&barrier);
    let (staged_tx, staged_rx) = mpsc::channel();
    let publisher = std::thread::spawn(move || {
        let mut index = index;
        let feed = Feed;
        let knowledge = common::EmptyKnowledge;
        let sources = SearchSources {
            tasks: &feed,
            knowledge: &knowledge,
            memories: &[],
        };
        index
            .reindex_with_pause(&sources, &|| {
                staged_tx.send(()).unwrap();
                resume.wait();
            })
            .unwrap();
    });
    staged_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let (opened_tx, opened_rx) = mpsc::channel();
    let recovery_path = path.clone();
    let recovery = std::thread::spawn(move || {
        let opened = SearchIndex::open_with_analyzer(&recovery_path, &Alternate);
        opened_tx
            .send(opened.map(|index| index.open_state()))
            .unwrap();
    });
    assert!(opened_rx.recv_timeout(Duration::from_millis(100)).is_err());
    barrier.wait();
    publisher.join().unwrap();
    assert_eq!(
        opened_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap()
            .unwrap(),
        OpenState::Recovered
    );
    recovery.join().unwrap();
}

#[test]
fn memory_enrollment_survives_post_commit_fault() {
    use noko_memory::store::{MemoryEntry, MemoryId, MemoryStore};
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = noko_clock::SystemClock;
    let a_path = path.join("memory-a");
    let b_path = path.join("memory-b");
    let a = MemoryStore::new(&a_path, &clock);
    let b = MemoryStore::new(&b_path, &clock);
    let id = MemoryId::new("db").unwrap();
    let entry = MemoryEntry {
        workflow_id: "workflow".into(),
        data: serde_json::json!("entry"),
    };
    a.save(&id, &entry).unwrap();
    b.save(&id, &entry).unwrap();
    let mut index = SearchIndex::open(&path).unwrap();
    index.sync_memory_store(&a).unwrap();
    assert!(
        index
            .sync_memory_store_after_commit(&b, || Err(SearchError::Invalid("injected")))
            .is_err()
    );
    let source = b.source_id().unwrap();
    assert!(
        index
            .watermark
            .enrolled_sources()
            .unwrap()
            .contains(&source)
    );
    assert_eq!(
        index.applied_seq(&format!("memory:{source}:db")).unwrap(),
        0
    );
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let memories = [&a];
    assert!(
        index
            .reindex(&SearchSources {
                tasks: &feed,
                knowledge: &knowledge,
                memories: &memories
            })
            .is_err()
    );
}

#[test]
fn healthy_open_proceeds_during_staging_and_index_waits() {
    use std::sync::{Arc, Barrier, mpsc};
    use std::time::Duration;
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let index = SearchIndex::open(&path).unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let release = Arc::clone(&barrier);
    let (staged_tx, staged_rx) = mpsc::channel();
    let publisher = std::thread::spawn(move || {
        let mut index = index;
        let feed = Feed;
        let knowledge = common::EmptyKnowledge;
        let sources = SearchSources {
            tasks: &feed,
            knowledge: &knowledge,
            memories: &[],
        };
        index
            .reindex_with_pause(&sources, &|| {
                staged_tx.send(()).unwrap();
                release.wait();
            })
            .unwrap();
    });
    staged_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let mut concurrent =
        SearchIndex::open_with_lock_timeout(&path, Duration::from_millis(300)).unwrap();
    assert_eq!(concurrent.open_state(), OpenState::Existing);
    let (finished_tx, finished_rx) = mpsc::channel();
    let writer = std::thread::spawn(move || {
        let feed = Feed;
        let knowledge = common::EmptyKnowledge;
        let result = concurrent.index(&SearchSources {
            tasks: &feed,
            knowledge: &knowledge,
            memories: &[],
        });
        finished_tx
            .send(result.map(|report| report.generation))
            .unwrap();
    });
    assert!(
        finished_rx
            .recv_timeout(Duration::from_millis(100))
            .is_err()
    );
    barrier.wait();
    publisher.join().unwrap();
    assert!(
        finished_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap()
            .is_ok()
    );
    writer.join().unwrap();
}

/// Turso keys WAL coordination by sidecar path, so a database recreated at
/// `sync.sqlite` cannot coexist in-process with a live handle on the renamed
/// inode (whose `-wal`/`-tshm` keep the same names). Recreation fails closed
/// while the stale handle lives, the stale handle cannot rebind, and recovery
/// succeeds (marking enrollment unverified) once the stale handle is closed.
#[test]
fn stale_writer_blocks_recreated_sync_database_until_closed() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut stale = SearchIndex::open(&path).unwrap();
    let search_path = path.join("search-index");
    std::fs::rename(
        search_path.join("sync.sqlite"),
        search_path.join("old.sqlite"),
    )
    .unwrap();
    assert!(SearchIndex::open(&path).is_err());
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    assert!(stale.index(&sources).is_err());
    drop(stale);
    let mut recovered = SearchIndex::open(&path).unwrap();
    assert!(recovered.status().unwrap().enrollment_unverified);
    recovered.index(&sources).unwrap();
    let status = recovered.status().unwrap();
    assert_eq!(status.applied_sequences.get("tasks"), Some(&1));
    assert!(status.enrollment_unverified);
}

#[test]
fn sync_database_keeps_synchronous_full() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let index = SearchIndex::open(&path).unwrap();
    assert_eq!(index.watermark.synchronous_level().unwrap(), 2);
    drop(index);
    let reopened = crate::watermark::Watermark::open(&path.join("search-index/sync.sqlite")).unwrap();
    assert_eq!(reopened.synchronous_level().unwrap(), 2);
    assert_eq!(
        crate::watermark::Watermark::in_memory()
            .unwrap()
            .synchronous_level()
            .unwrap(),
        2
    );
}

#[test]
fn orphan_sidecars_are_not_replayed_into_a_recreated_sync_database() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let search_path = path.join("search-index");
    drop(SearchIndex::open(&path).unwrap());
    std::fs::remove_file(search_path.join("sync.sqlite")).unwrap();
    for name in crate::watermark::SIDECARS {
        std::fs::write(search_path.join(name), b"foreign frames").unwrap();
    }
    let recovered = SearchIndex::open(&path).unwrap();
    assert!(recovered.status().unwrap().enrollment_unverified);
    assert!(!search_path.join("sync.sqlite-shm").exists());
    for name in ["sync.sqlite-wal", "sync.sqlite-tshm"] {
        let file = search_path.join(name);
        assert!(
            !file.exists() || std::fs::read(&file).unwrap() != b"foreign frames",
            "{name} was reused"
        );
    }
}

#[test]
fn incompatible_stale_writer_fails_closed() {
    struct Alternate;
    impl analyzer::AnalyzerProvider for Alternate {
        fn identity(&self) -> &str {
            "alternate-test"
        }
        fn analyzer(&self) -> tantivy::tokenizer::TextAnalyzer {
            analyzer::analyzer()
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let mut stale = SearchIndex::open(&path).unwrap();
    let alternate = SearchIndex::open_with_analyzer(&path, &Alternate).unwrap();
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    assert!(
        stale
            .index(&SearchSources {
                tasks: &feed,
                knowledge: &knowledge,
                memories: &[]
            })
            .is_err()
    );
    assert_eq!(alternate.status().unwrap().document_count, 0);
}

#[test]
fn direct_reindex_corrupt_metadata_requires_explicit_adoption() {
    use crate::reindex::ReindexFault;
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    drop(SearchIndex::open(&path).unwrap());
    std::fs::write(path.join("search-index/sync.sqlite"), b"corrupt").unwrap();
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    assert!(SearchIndex::reindex_at(&path, &sources, ReindexOptions::default()).is_err());
    let allow = ReindexOptions {
        allow_omitted_memory_sources: true,
    };
    assert!(
        SearchIndex::reindex_at_with_fault(
            &path,
            &analyzer::DefaultAnalyzerProvider,
            &sources,
            allow,
            ReindexFault::AfterParentSyncBeforeCutover
        )
        .is_err()
    );
    let recovered = SearchIndex::open(&path).unwrap();
    assert!(recovered.status().unwrap().enrollment_unverified);
    drop(recovered);
    assert!(SearchIndex::reindex_at(&path, &sources, ReindexOptions::default()).is_err());
    let (adopted, _) = SearchIndex::reindex_at(&path, &sources, allow).unwrap();
    assert!(!adopted.status().unwrap().enrollment_unverified);
}

#[test]
fn recovery_marker_remains_sticky_without_any_index_files() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let search = path.join("search-index");
    noko_fsafe::ensure_private_dir(&search, &noko_fsafe::PrivateDirOptions::default()).unwrap();
    let root = noko_fsafe::Root::open(&search, true, None).unwrap();
    crate::generation::mark_enrollment_loss(&root).unwrap();
    let index = SearchIndex::open(&path).unwrap();
    assert!(index.status().unwrap().enrollment_unverified);
}

#[test]
fn recovery_marker_survives_post_cutover_fault_without_losing_documents() {
    use crate::reindex::ReindexFault;
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    drop(SearchIndex::open(&path).unwrap());
    std::fs::write(path.join("search-index/sync.sqlite"), b"corrupt").unwrap();
    let feed = Feed;
    let knowledge = common::EmptyKnowledge;
    let sources = SearchSources {
        tasks: &feed,
        knowledge: &knowledge,
        memories: &[],
    };
    let allow = ReindexOptions {
        allow_omitted_memory_sources: true,
    };
    assert!(
        SearchIndex::reindex_at_with_fault(
            &path,
            &analyzer::DefaultAnalyzerProvider,
            &sources,
            allow,
            ReindexFault::AfterCutoverBeforeCleanup
        )
        .is_err()
    );
    let reopened = SearchIndex::open(&path).unwrap();
    assert_eq!(reopened.status().unwrap().document_count, 1);
    assert!(reopened.status().unwrap().enrollment_unverified);
    drop(reopened);
    let (adopted, _) = SearchIndex::reindex_at(&path, &sources, allow).unwrap();
    assert!(!adopted.status().unwrap().enrollment_unverified);
    assert!(!crate::generation::enrollment_loss_marker_exists(&path.join("search-index")).unwrap());
}
