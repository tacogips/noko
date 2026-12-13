#![forbid(unsafe_code)]
mod support;
use noko_clock::SystemClock;
use noko_memory::store::{
    MemoryEntry, MemoryId, MemoryQuery, MemoryStore, SearchQuery,
    records::{RecordInput, RecordQuery},
};
use serde_json::json;

#[test]
fn reopened_workflow_records_match_regex_and_preserve_legacy_rows() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let id = MemoryId::new("chat-memory").unwrap();
    let store = MemoryStore::new(&root, &clock);
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "legacy".into(),
                data: json!({"old":true}),
            },
        )
        .unwrap();
    let input = RecordInput {
        node_id: Some("node".into()),
        tags: vec!["one".into()],
        related_record_ids: vec![],
        files: Some(vec![json!({"path":"safe/file"})]),
        payload: json!({"text":"abc abc"}),
    };
    let saved = store.save_record(&id, "owner", &input).unwrap();
    drop(store);
    let reopened = MemoryStore::new(&root, &clock);
    let patterns = vec!["no match".into(), r"(abc) \1".into()];
    let tags = vec!["missing".into(), "one".into()];
    let query = RecordQuery {
        workflow_id: "owner",
        node_id: Some("node"),
        patterns: &patterns,
        tags: &tags,
        related_record_ids: &[],
        limit: 30,
        max_payload_bytes: 1000,
        limits: Default::default(),
    };
    assert_eq!(
        reopened.query_records(&id, &query).unwrap()[0].record_id,
        saved.record_id
    );
    let updated = RecordInput {
        files: None,
        payload: json!({"text":"updated"}),
        ..input
    };
    assert!(
        reopened
            .update_record(&id, "foreign", None, saved.record_id, &updated)
            .is_err()
    );
    assert_eq!(
        reopened
            .update_record(&id, "owner", Some("node"), saved.record_id, &updated)
            .unwrap()
            .files,
        vec![json!({"path":"safe/file"})]
    );
    assert_eq!(
        reopened
            .load(
                &id,
                &MemoryQuery {
                    workflow_id: Some("legacy".into())
                }
            )
            .unwrap()[0]
            .data,
        json!({"old":true})
    );
    let bad = vec!["[".into()];
    let query = RecordQuery {
        patterns: &bad,
        ..query
    };
    assert!(reopened.query_records(&id, &query).is_err());
    let lookaround = vec!["updated(?=\\\")".into()];
    let query = RecordQuery {
        patterns: &lookaround,
        tags: &[],
        ..query
    };
    assert_eq!(reopened.query_records(&id, &query).unwrap().len(), 1);
    let mut limits = query.limits;
    limits.max_pattern_bytes = 2;
    assert!(
        reopened
            .query_records(&id, &RecordQuery { limits, ..query })
            .is_err()
    );
    let unsupported = vec![r"\X".into()];
    let error = reopened
        .query_records(
            &id,
            &RecordQuery {
                patterns: &unsupported,
                ..query
            },
        )
        .unwrap_err();
    assert!(error.to_string().contains(r"\X"));
    let mut limits = query.limits;
    limits.max_haystack_bytes = 1;
    assert!(
        reopened
            .query_records(&id, &RecordQuery { limits, ..query })
            .is_err()
    );
}

#[test]
fn pre_index_records_are_backfilled_and_scoped_in_timestamp_id_order() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let id = MemoryId::new("pre-index").unwrap();
    let store = MemoryStore::new(&root, &clock);
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "owner".into(),
                data: json!({"legacy": true}),
            },
        )
        .unwrap();
    drop(store);

    // Construct the previously deployed rich-record schema without a lookup table.
    let conn = support::raw(&root.join("pre-index.sqlite"));
    conn.execute_batch("CREATE TABLE memory_record_details (entry_id INTEGER PRIMARY KEY REFERENCES memory_entries(id), node_id TEXT, registered_at TEXT NOT NULL, tags TEXT NOT NULL, related_ids TEXT NOT NULL, files TEXT NOT NULL)").unwrap();
    let insert = |workflow: &str, node: &str, timestamp: &str| {
        conn.execute(
            "INSERT INTO memory_entries(workflow_id,data) VALUES(?1,'{}')",
            noko_sqlitex::turso::params![workflow],
        )
        .unwrap();
        let entry_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO memory_record_details VALUES(?1,?2,?3,'[]','[]','[]')",
            noko_sqlitex::turso::params![entry_id, node, timestamp],
        )
        .unwrap();
        entry_id
    };
    let old = insert("owner", "selected", "2025-01-01T00:00:00Z");
    let same_time_first = insert("owner", "selected", "2026-01-01T00:00:00Z");
    let other_node = insert("owner", "other", "2026-01-02T00:00:00Z");
    let same_time_last = insert("owner", "selected", "2026-01-01T00:00:00Z");
    for _ in 0..200 {
        insert("unrelated", "selected", "2027-01-01T00:00:00Z");
        insert("unrelated", "other", "2027-01-01T00:00:00Z");
    }
    drop(conn);

    let reopened = MemoryStore::new(&root, &clock);
    let limits = noko_memory::store::records::RecordQueryLimits {
        max_scan_rows: 4,
        ..Default::default()
    };
    let query = RecordQuery {
        workflow_id: "owner",
        node_id: None,
        patterns: &[],
        tags: &[],
        related_record_ids: &[],
        limit: 10,
        max_payload_bytes: 1000,
        limits,
    };
    let ids = |query: &RecordQuery<'_>| {
        reopened
            .query_records(&id, query)
            .unwrap()
            .into_iter()
            .map(|record| record.record_id)
            .collect::<Vec<_>>()
    };
    assert_eq!(
        ids(&query),
        vec![other_node, same_time_last, same_time_first, old]
    );
    assert_eq!(
        ids(&RecordQuery {
            node_id: Some("selected"),
            ..query
        }),
        vec![same_time_last, same_time_first, old]
    );
    assert_eq!(
        reopened
            .load(
                &id,
                &MemoryQuery {
                    workflow_id: Some("owner".into())
                }
            )
            .unwrap()
            .len(),
        5
    );
    drop(reopened);

    let reopened = MemoryStore::new(&root, &clock);
    assert_eq!(reopened.query_records(&id, &query).unwrap().len(), 4);
    let conn = support::raw(&root.join("pre-index.sqlite"));
    let count: i64 = conn
        .query_row("SELECT count(*) FROM memory_record_lookup", (), |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(count, 404);
    conn.execute(
        "UPDATE memory_entries SET data=zeroblob(1000001) WHERE id=?1",
        noko_sqlitex::turso::params![same_time_last],
    )
    .unwrap();
    let error = reopened.query_records(&id, &query).unwrap_err();
    assert!(error.to_string().contains("scan limit exceeded"));

    conn.execute(
        "UPDATE memory_entries SET data='{}' WHERE id=?1",
        noko_sqlitex::turso::params![same_time_last],
    )
    .unwrap();
    conn.execute(
        "UPDATE memory_record_lookup SET workflow_id='other-owner' WHERE entry_id=?1",
        noko_sqlitex::turso::params![same_time_last],
    )
    .unwrap();
    let error = reopened
        .query_records(
            &id,
            &RecordQuery {
                workflow_id: "other-owner",
                limit: 1,
                ..query
            },
        )
        .unwrap_err();
    assert!(error.to_string().contains("record lookup is inconsistent"));
}

#[test]
fn search_text_uses_sorted_keys() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let clock = SystemClock;
    let id = MemoryId::new("ordered").unwrap();
    let store = MemoryStore::new(&root, &clock);
    let data = json!({"z": 1, "a": {"y": 2, "b": 3}});
    store
        .save(
            &id,
            &MemoryEntry {
                workflow_id: "flow".into(),
                data: data.clone(),
            },
        )
        .unwrap();
    let text = r#"{"a":{"b":3,"y":2},"z":1}"#.to_owned();
    struct Candidate;
    impl noko_memory::store::MemoryTextSearcher for Candidate {
        fn search_memory_entries(
            &mut self,
            _: &MemoryStore<'_>,
            _: &MemoryId,
            _: &SearchQuery,
        ) -> Result<Vec<i64>, noko_memory::store::MemoryError> {
            Ok(vec![1])
        }
    }
    let found = store
        .search(&id, &SearchQuery::new(text), &mut Candidate)
        .unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].data, data);
    let db = support::raw(&root.join("ordered.sqlite"));
    let references: i64 = db
        .query_row(
            "SELECT count(*) FROM memory_entry_references WHERE entry_id=1",
            (),
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(references, 1);
}
