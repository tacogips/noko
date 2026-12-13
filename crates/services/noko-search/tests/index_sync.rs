#![forbid(unsafe_code)]
use std::cell::Cell;

mod common;
use common::EmptyKnowledge;
use noko_search::{SearchDocument, SearchIndex, TaskChange, TaskChangeFeed};

struct Feed {
    calls: Cell<usize>,
    since: Cell<u64>,
}
impl Feed {
    fn new() -> Self {
        Self {
            calls: Cell::new(0),
            since: Cell::new(0),
        }
    }
}
impl TaskChangeFeed for Feed {
    fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
        self.calls.set(self.calls.get() + 1);
        self.since.set(seq);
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
fn restart_opens_without_reindex() {
    let root = tempfile::tempdir().unwrap();
    let feed = Feed::new();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(index.was_rebuilt());
    index.sync(&feed, &EmptyKnowledge).unwrap();
    drop(index);
    let mut reopened = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(!reopened.was_rebuilt());
    assert_eq!(reopened.applied_seq("tasks").unwrap(), 1);
    reopened.sync(&feed, &EmptyKnowledge).unwrap();
    assert_eq!(feed.since.get(), 1);
}
#[test]
fn rebuild_on_schema_version_change() {
    let root = tempfile::tempdir().unwrap();
    let feed = Feed::new();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync(&feed, &EmptyKnowledge).unwrap();
    let db_path = index.path().join("sync.sqlite");
    drop(index);
    let db = common::open_rw(&db_path);
    db.connection()
        .execute("UPDATE sync_state SET schema_version = 999", ())
        .unwrap();
    drop(db);
    let mut rebuilt = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(rebuilt.was_rebuilt());
    assert_eq!(rebuilt.applied_seq("tasks").unwrap(), 0);
    rebuilt.sync(&feed, &EmptyKnowledge).unwrap();
    assert_eq!(feed.since.get(), 0);
}
#[test]
fn corrupt_index_triggers_rebuild() {
    let root = tempfile::tempdir().unwrap();
    let feed = Feed::new();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync(&feed, &EmptyKnowledge).unwrap();
    let meta = index.active_generation_path().join("meta.json");
    drop(index);
    std::fs::write(meta, b"corrupt").unwrap();
    let mut rebuilt = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(rebuilt.was_rebuilt());
    assert_eq!(rebuilt.applied_seq("tasks").unwrap(), 0);
    rebuilt.sync(&feed, &EmptyKnowledge).unwrap();
    assert_eq!(feed.since.get(), 0);
}

#[test]
fn real_knowledge_syncs_and_deletes_notes_across_pages() {
    use noko_knowledge::{KnowledgeStore, Provenance};
    use noko_search::retrieve::{RetrievalQuery, SearchScope};
    let root = tempfile::tempdir().unwrap();
    let (_knowledge_dir, knowledge) = common::knowledge_store();
    let mut visible = knowledge
        .upsert_note(common::note("# searchable title\nbody", Some("alpha")))
        .unwrap();
    let topicless = knowledge
        .upsert_note(common::note("# searchable hidden", None))
        .unwrap();
    // More than one page of changes, while keeping a single record to avoid large indexes.
    for _ in 0..513 {
        let mut update = common::note("# searchable title\nbody", Some("alpha"));
        update.id = Some(visible.id);
        update.expected_revision = Some(visible.revision);
        visible = knowledge.upsert_note(update).unwrap();
    }
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    index.sync(&Feed::new(), &knowledge).unwrap();
    assert!(index.applied_seq("knowledge").unwrap() > 512);
    let mut query = RetrievalQuery {
        text: "searchable".into(),
        topic: None,
        allowed_topics: vec!["alpha".into()],
        classes: vec!["category".into()],
        limit: 50,
        expand_graph: false,
        scope: SearchScope::Knowledge,
    };
    let hits = index.retrieve(&query, &[]).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].doc_key, format!("note:{}", visible.id.0));
    // A delegated topic-only scope cannot retrieve a topicless local-owner note.
    query.topic = Some("alpha".into());
    let delegated_hits = index.retrieve(&query, &[]).unwrap();
    assert!(
        delegated_hits
            .iter()
            .any(|hit| hit.doc_key == format!("note:{}", visible.id.0))
    );
    assert!(
        delegated_hits
            .iter()
            .all(|hit| hit.doc_key != format!("note:{}", topicless.id.0))
    );
    query.topic = None;
    query.classes.clear();
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 1);
    query.allowed_topics = vec![noko_search::schema::LOCAL_OWNER_SCOPE.into()];
    let local_hits = index.retrieve(&query, &[]).unwrap();
    assert_eq!(local_hits.len(), 1);
    assert_eq!(local_hits[0].doc_key, format!("note:{}", topicless.id.0));
    query.allowed_topics = vec!["alpha".into()];
    knowledge
        .delete_note(visible.id, Some(visible.revision), Provenance::Human, false)
        .unwrap();
    index.sync(&Feed::new(), &knowledge).unwrap();
    assert!(index.retrieve(&query, &[]).unwrap().is_empty());
}

#[test]
fn analyzer_identity_change_rebuilds_index() {
    struct Alternate;
    impl noko_search::analyzer::AnalyzerProvider for Alternate {
        fn identity(&self) -> &str {
            "alternate-v1"
        }
        fn analyzer(&self) -> tantivy::tokenizer::TextAnalyzer {
            noko_search::analyzer::analyzer()
        }
    }
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut index = SearchIndex::open(&path).unwrap();
    index.sync(&Feed::new(), &EmptyKnowledge).unwrap();
    drop(index);
    let rebuilt = SearchIndex::open_with_analyzer(&path, &Alternate).unwrap();
    assert!(rebuilt.was_rebuilt());
    assert_eq!(rebuilt.applied_seq("tasks").unwrap(), 0);
    drop(rebuilt);
    assert!(
        !SearchIndex::open_with_analyzer(&path, &Alternate)
            .unwrap()
            .was_rebuilt()
    );
}

#[test]
fn concurrent_rebuild_recheck_downgrades_lifecycle_lock() {
    use std::sync::mpsc;
    use std::time::Duration;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    drop(SearchIndex::open(&path).unwrap());
    let db = common::open_rw(&path.join("search-index/sync.sqlite"));
    db.connection()
        .execute("UPDATE sync_state SET schema_version = 999", ())
        .unwrap();
    drop(db);
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path.join("search-index/lifecycle.lock"))
        .unwrap();
    lock.lock_shared().unwrap();
    let (opened_tx, opened_rx) = mpsc::channel();
    let mut releases = Vec::new();
    let mut handles = Vec::new();
    for id in 0..2 {
        let path = path.clone();
        let opened = opened_tx.clone();
        let (release, wait) = mpsc::channel();
        releases.push(release);
        handles.push(std::thread::spawn(move || {
            let index = SearchIndex::open(&path).unwrap();
            opened.send((id, index.was_rebuilt())).unwrap();
            wait.recv().unwrap();
            drop(index);
        }));
    }
    std::thread::sleep(Duration::from_millis(200));
    lock.unlock().unwrap();
    let (first, rebuilt) = opened_rx.recv_timeout(Duration::from_secs(3)).unwrap();
    assert!(rebuilt);
    releases[first].send(()).unwrap();
    let (second, rebuilt) = opened_rx.recv_timeout(Duration::from_secs(3)).unwrap();
    assert!(!rebuilt);
    // An opener can acquire a shared lock while the second index remains alive.
    let third = SearchIndex::open(&path).unwrap();
    assert!(!third.was_rebuilt());
    drop(third);
    releases[second].send(()).unwrap();
    for handle in handles {
        handle.join().unwrap();
    }
}

#[test]
fn lifecycle_lock_timeout_uses_injected_deadline() {
    use std::time::Duration;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    drop(SearchIndex::open(&path).unwrap());
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path.join("search-index/lifecycle.lock"))
        .unwrap();
    lock.lock().unwrap();
    assert!(matches!(
        SearchIndex::open_with_lock_timeout(&path, Duration::ZERO),
        Err(noko_search::SearchError::LockTimeout)
    ));
    lock.unlock().unwrap();
}

#[test]
fn v1_uuid_topic_facets_are_removed_on_v2_rebuild() {
    use noko_search::retrieve::{RetrievalQuery, SearchScope};
    struct TopicFeed(&'static str);
    impl TaskChangeFeed for TopicFeed {
        fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
            Ok(if seq == 0 {
                vec![TaskChange {
                    seq: 1,
                    doc_key: "item:1".into(),
                    document: Some(SearchDocument {
                        doc_key: "item:1".into(),
                        kind: "item".into(),
                        topic: Some(self.0.into()),
                        classes: vec![],
                        library: None,
                        title: "needle".into(),
                        body: String::new(),
                        updated_at: "2026-01-01".into(),
                    }),
                }]
            } else {
                vec![]
            })
        }
    }
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let uuid = "a1b2c3d4-1111-2222-3333-444444444444";
    // Build the historical on-disk fixture directly, including its UUID facet.
    drop(SearchIndex::open(&path).unwrap());
    let index_dir = path.join("search-index");
    for entry in std::fs::read_dir(&index_dir).unwrap() {
        let entry = entry.unwrap();
        let name = entry.file_name();
        let name = name.to_str().unwrap();
        if !name.starts_with("sync.sqlite") && name != "lifecycle.lock" && name != "sync.lock" {
            if entry.file_type().unwrap().is_dir() {
                std::fs::remove_dir_all(entry.path()).unwrap();
            } else {
                std::fs::remove_file(entry.path()).unwrap();
            }
        }
    }
    common::open_rw(&index_dir.join("sync.sqlite"))
        .connection()
        .execute("DELETE FROM index_meta", ())
        .unwrap();
    use tantivy::schema::{
        FacetOptions, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing, TextOptions,
    };
    let mut builder = Schema::builder();
    let key = builder.add_text_field("doc_key", STRING | STORED);
    let kind = builder.add_text_field("kind", STRING | STORED);
    let facet = FacetOptions::default().set_stored();
    let topic = builder.add_facet_field("topic", facet.clone());
    builder.add_facet_field("class", facet.clone());
    builder.add_facet_field("library", facet);
    let text = TextOptions::default().set_stored().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("noko_text")
            .set_index_option(IndexRecordOption::WithFreqsAndPositions),
    );
    let title = builder.add_text_field("title", text.clone());
    let body = builder.add_text_field("body", text);
    let updated = builder.add_text_field("updated_at", STRING | STORED);
    let old_index = tantivy::Index::create_in_dir(&index_dir, builder.build()).unwrap();
    old_index
        .tokenizers()
        .register("noko_text", noko_search::analyzer::analyzer());
    let mut writer = old_index.writer(15_000_000).unwrap();
    let mut doc = tantivy::TantivyDocument::default();
    doc.add_text(key, "item:1");
    doc.add_text(kind, "item");
    doc.add_facet(topic, noko_search::schema::topic_facet(uuid));
    doc.add_text(title, "needle");
    doc.add_text(body, "");
    doc.add_text(updated, "2026-01-01");
    writer.add_document(doc).unwrap();
    writer.commit().unwrap();
    drop(writer);
    let reader = old_index.reader().unwrap();
    let facet_query = tantivy::query::TermQuery::new(
        tantivy::Term::from_facet(topic, &noko_search::schema::topic_facet(uuid)),
        IndexRecordOption::Basic,
    );
    assert_eq!(
        reader
            .searcher()
            .search(&facet_query, &tantivy::collector::Count)
            .unwrap(),
        1
    );
    drop(reader);
    drop(old_index);
    let query = |topic: &str| RetrievalQuery {
        text: "needle".into(),
        topic: None,
        allowed_topics: vec![topic.into()],
        classes: vec![],
        limit: 10,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    let db = common::open_rw(&path.join("search-index/sync.sqlite"));
    db.connection()
        .execute("UPDATE sync_state SET schema_version=1", ())
        .unwrap();
    drop(db);
    let mut rebuilt = SearchIndex::open(&path).unwrap();
    assert!(rebuilt.was_rebuilt());
    assert!(rebuilt.retrieve(&query(uuid), &[]).unwrap().is_empty());
    rebuilt
        .sync(&TopicFeed("topic:alpha"), &EmptyKnowledge)
        .unwrap();
    assert!(rebuilt.retrieve(&query(uuid), &[]).unwrap().is_empty());
    assert_eq!(
        rebuilt.retrieve(&query("topic:alpha"), &[]).unwrap().len(),
        1
    );
}

#[test]
fn lifecycle_lock_wait_succeeds_before_deadline() {
    use std::time::Duration;
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    drop(SearchIndex::open(&path).unwrap());
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path.join("search-index/lifecycle.lock"))
        .unwrap();
    lock.lock().unwrap();
    let release = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        lock.unlock().unwrap();
    });
    let opened = SearchIndex::open_with_lock_timeout(&path, Duration::from_secs(1));
    release.join().unwrap();
    assert!(opened.is_ok());
}

#[test]
fn sync_waits_for_cross_process_lock_before_reading_feed() {
    use std::sync::mpsc;
    use std::time::Duration;
    struct SignalingFeed(mpsc::Sender<()>);
    impl TaskChangeFeed for SignalingFeed {
        fn changes_since(&self, _: u64) -> noko_search::Result<Vec<TaskChange>> {
            self.0.send(()).unwrap();
            Ok(vec![])
        }
    }
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let index = SearchIndex::open(&path).unwrap();
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(index.path().join("sync.lock"))
        .unwrap();
    lock.lock().unwrap();
    let (tx, rx) = mpsc::channel();
    let thread = std::thread::spawn(move || {
        let mut index = index;
        index.sync(&SignalingFeed(tx), &EmptyKnowledge)
    });
    let ran_while_locked = rx.recv_timeout(Duration::from_millis(300)).is_ok();
    lock.unlock().unwrap();
    thread.join().unwrap().unwrap();
    assert!(
        !ran_while_locked,
        "sync read the feed while sync.lock was held"
    );
}

#[test]
fn concurrent_index_handles_preserve_committed_documents() {
    use noko_search::retrieve::{RetrievalQuery, SearchScope};
    use std::sync::{Arc, Barrier};
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let first = SearchIndex::open(&path).unwrap();
    let second = SearchIndex::open(&path).unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let threads: Vec<_> = [first, second]
        .into_iter()
        .map(|mut index| {
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                barrier.wait();
                index.sync(&Feed::new(), &EmptyKnowledge).unwrap();
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
    let index = SearchIndex::open(&path).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 1);
    let query = RetrievalQuery {
        text: "Example".into(),
        topic: None,
        allowed_topics: vec!["alpha".into()],
        classes: vec![],
        limit: 10,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 1);
}

#[test]
fn concurrent_sync_indexes_changes_arriving_during_another_sync() {
    use noko_search::retrieve::{RetrievalQuery, SearchScope};
    use std::sync::{Arc, Mutex, mpsc};
    use std::time::Duration;

    struct PausedFeed {
        changes: Arc<Mutex<Vec<TaskChange>>>,
        entered: mpsc::Sender<u64>,
        release: Option<mpsc::Receiver<()>>,
    }
    impl TaskChangeFeed for PausedFeed {
        fn changes_since(&self, seq: u64) -> noko_search::Result<Vec<TaskChange>> {
            let changes = self
                .changes
                .lock()
                .unwrap()
                .iter()
                .filter(|c| c.seq > seq)
                .cloned()
                .collect();
            self.entered.send(seq).unwrap();
            if let Some(release) = &self.release {
                release.recv_timeout(Duration::from_secs(5)).unwrap();
            }
            Ok(changes)
        }
    }
    fn change(seq: u64) -> TaskChange {
        let key = format!("item:{seq}");
        TaskChange {
            seq,
            doc_key: key.clone(),
            document: Some(SearchDocument {
                doc_key: key,
                kind: "item".into(),
                topic: Some("alpha".into()),
                classes: vec![],
                library: None,
                title: "Example".into(),
                body: "Text".into(),
                updated_at: "2026-01-01".into(),
            }),
        }
    }

    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut first = SearchIndex::open(&path).unwrap();
    let mut second = SearchIndex::open(&path).unwrap();
    let changes = Arc::new(Mutex::new(vec![change(1)]));
    let (first_entered_tx, first_entered_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let first_feed = PausedFeed {
        changes: changes.clone(),
        entered: first_entered_tx,
        release: Some(release_rx),
    };
    let first_thread = std::thread::spawn(move || first.sync(&first_feed, &EmptyKnowledge));
    assert_eq!(
        first_entered_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap(),
        0
    );
    changes.lock().unwrap().push(change(2));
    let (second_entered_tx, second_entered_rx) = mpsc::channel();
    let second_feed = PausedFeed {
        changes,
        entered: second_entered_tx,
        release: None,
    };
    let second_thread = std::thread::spawn(move || second.sync(&second_feed, &EmptyKnowledge));
    let second_entered_early = second_entered_rx.recv_timeout(Duration::from_millis(300));
    release_tx.send(()).unwrap();
    first_thread.join().unwrap().unwrap();
    second_thread.join().unwrap().unwrap();
    assert!(
        second_entered_early.is_err(),
        "second sync bypassed sync.lock"
    );
    assert_eq!(
        second_entered_rx
            .recv_timeout(Duration::from_secs(5))
            .unwrap(),
        1
    );

    let index = SearchIndex::open(&path).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 2);
    let query = RetrievalQuery {
        text: "Example".into(),
        topic: None,
        allowed_topics: vec!["alpha".into()],
        classes: vec![],
        limit: 10,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    assert_eq!(index.retrieve(&query, &[]).unwrap().len(), 2);
}

#[test]
fn empty_feeds_sync_is_a_noop_that_keeps_watermark_and_documents() {
    let root = tempfile::tempdir().unwrap();
    let feed = Feed::new();
    let mut index = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    // Nothing to apply on a fresh index.
    index.sync(&NoChanges, &EmptyKnowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 0);
    assert_eq!(index.applied_seq("knowledge").unwrap(), 0);
    index.sync(&feed, &EmptyKnowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 1);
    // Nothing new: watermark and persisted state are unchanged across reopen.
    index.sync(&NoChanges, &EmptyKnowledge).unwrap();
    assert_eq!(index.applied_seq("tasks").unwrap(), 1);
    drop(index);
    let reopened = SearchIndex::open(&root.path().canonicalize().unwrap()).unwrap();
    assert!(!reopened.was_rebuilt());
    assert_eq!(reopened.applied_seq("tasks").unwrap(), 1);
}

struct NoChanges;
impl TaskChangeFeed for NoChanges {
    fn changes_since(&self, _: u64) -> noko_search::Result<Vec<TaskChange>> {
        Ok(vec![])
    }
}

#[test]
fn empty_feed_sync_reloads_reader_to_see_other_handle_commits() {
    use noko_search::retrieve::{RetrievalQuery, SearchScope};
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut a = SearchIndex::open(&path).unwrap();
    let mut b = SearchIndex::open(&path).unwrap();
    a.sync(&Feed::new(), &EmptyKnowledge).unwrap();
    b.sync(&NoChanges, &EmptyKnowledge).unwrap();
    let query = RetrievalQuery {
        text: "Example".into(),
        topic: None,
        allowed_topics: vec!["alpha".into()],
        classes: vec![],
        limit: 10,
        expand_graph: false,
        scope: SearchScope::Tasks,
    };
    assert_eq!(b.retrieve(&query, &[]).unwrap().len(), 1);
}
