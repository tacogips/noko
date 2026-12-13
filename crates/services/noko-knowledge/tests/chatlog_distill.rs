use noko_clock::SystemClock;
use noko_fsafe::Root;
use noko_knowledge::{
    ChatLogArchive, DistillOutcome, DistillRequest, KnowledgeError, KnowledgeStore, NoteCategory,
    NoteId, Provenance, SqliteKnowledgeStore, TagClass, UpsertNote,
};
use noko_redact::Redactor;
use std::sync::Arc;
use tempfile::TempDir;

fn setup() -> (TempDir, SqliteKnowledgeStore) {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = dir.path().canonicalize().unwrap();
    let root = Root::open(&path, true, None).unwrap();
    let store = SqliteKnowledgeStore::open(
        path.join("knowledge.sqlite"),
        root,
        Redactor::new(),
        Arc::new(SystemClock),
    )
    .unwrap();
    (dir, store)
}
fn archive(store: &SqliteKnowledgeStore) -> NoteId {
    store
        .archive_chat_log(ChatLogArchive {
            library: "lib".into(),
            notebook: "book".into(),
            thread_ref: "thread-1".into(),
            topic: Some("topic".into()),
            transcript: vec!["human: hello".into()],
            linked_artifact_refs: vec!["artifact:one".into()],
        })
        .unwrap()
}

#[test]
fn chat_log_archive_is_idempotent_by_thread() {
    let (_dir, store) = setup();
    let first = archive(&store);
    let second = archive(&store);
    assert_eq!(first, second);
    assert_eq!(store.list_notes().unwrap().len(), 1);
    assert_eq!(store.get_note(first).unwrap().unwrap().revision, 1);
}
fn request(source: NoteId) -> DistillRequest {
    DistillRequest {
        source_chat_log: source,
        library: "lib".into(),
        notebook: "book".into(),
        title: "Useful Insight".into(),
        body_markdown: "# Useful Insight\nDistilled".into(),
        topic: Some("topic".into()),
        tags: vec![],
        expected_revision: None,
    }
}
fn note(provenance: Provenance) -> UpsertNote {
    UpsertNote {
        id: None,
        library: "lib".into(),
        notebook: "book".into(),
        body_markdown: "# Useful Insight\nExisting".into(),
        provenance,
        tags: vec![],
        topic: Some("topic".into()),
        expected_revision: None,
        actor: provenance,
        human_override: false,
    }
}
#[test]
fn chat_log_is_immutable_via_api() {
    let (_dir, store) = setup();
    let id = archive(&store);
    let record = store.get_note(id).unwrap().unwrap();
    assert!(record.read_only);
    assert_eq!(record.category, NoteCategory::ChatLog);
    assert_eq!(record.provenance, Provenance::System);
    let mut update = note(Provenance::Human);
    update.id = Some(id);
    update.expected_revision = Some(record.revision);
    update.human_override = true;
    update.tags.push((TagClass::Topic, "changed".into()));
    assert!(matches!(
        store.upsert_note(update),
        Err(KnowledgeError::Protected)
    ));
    assert!(matches!(
        store.delete_note(id, Some(record.revision), Provenance::Human, true),
        Err(KnowledgeError::Protected)
    ));
    assert_eq!(store.get_note(id).unwrap(), Some(record));
}
#[test]
fn chat_log_is_immutable_via_raw_sql() {
    let (dir, store) = setup();
    let id = archive(&store);
    let before = store.get_note(id).unwrap();
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    assert!(db.connection().execute("INSERT OR REPLACE INTO notes SELECT id,library,notebook,title,slug,'changed',provenance,0,category,revision,topic FROM notes WHERE id=?1", noko_sqlitex::turso::params![id.0.to_string()]).is_err());
    assert_eq!(store.get_note(id).unwrap(), before);
    assert!(
        db.connection()
            .execute(
                "UPDATE notes SET body_markdown='changed' WHERE id=?1",
                noko_sqlitex::turso::params![id.0.to_string()]
            )
            .is_err()
    );
    assert!(
        db.connection()
            .execute(
                "DELETE FROM notes WHERE id=?1",
                noko_sqlitex::turso::params![id.0.to_string()]
            )
            .is_err()
    );
    assert!(
        db.connection()
            .execute(
                "INSERT INTO note_tags(note_id,class,value) VALUES(?1,'x','x')",
                noko_sqlitex::turso::params![id.0.to_string()]
            )
            .is_err()
    );
}
#[test]
fn distill_updates_existing_ai_note() {
    let (dir, store) = setup();
    let source = archive(&store);
    let original = store.upsert_note(note(Provenance::Ai)).unwrap();
    let mut req = request(source);
    req.expected_revision = Some(original.revision);
    assert_eq!(
        store.distill_into_category(req).unwrap(),
        DistillOutcome::Updated(original.id, original.revision + 1)
    );
    assert_eq!(
        store.get_note(original.id).unwrap().unwrap().body_markdown,
        "# Useful Insight\nDistilled"
    );
    let mut stale = request(source);
    stale.expected_revision = Some(original.revision);
    assert!(matches!(
        store.distill_into_category(stale),
        Err(KnowledgeError::StaleRevision)
    ));
    assert_link(&dir, original.id, source);
}
#[test]
fn distill_skips_human_note() {
    let (dir, store) = setup();
    let source = archive(&store);
    let original = store.upsert_note(note(Provenance::Human)).unwrap();
    assert_eq!(
        store.distill_into_category(request(source)).unwrap(),
        DistillOutcome::SkippedProtected(original.id)
    );
    assert_link(&dir, original.id, source);
    assert_eq!(store.get_note(original.id).unwrap(), Some(original));
}
#[test]
fn distill_creates_with_derived_from_link() {
    let (dir, store) = setup();
    let source = archive(&store);
    let DistillOutcome::Created(id) = store.distill_into_category(request(source)).unwrap() else {
        panic!("expected creation")
    };
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    let count: u32 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM note_links WHERE src=?1 AND dst=?2 AND kind='derived-from'",
            noko_sqlitex::turso::params![id.0.to_string(), source.0.to_string()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

fn assert_link(dir: &TempDir, id: NoteId, source: NoteId) {
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    let count: u32 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM note_links WHERE src=?1 AND dst=?2 AND kind='derived-from'",
            noko_sqlitex::turso::params![id.0.to_string(), source.0.to_string()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}
#[test]
fn distill_skips_system_and_read_only_notes() {
    for read_only in [false, true] {
        let (dir, store) = setup();
        let source = archive(&store);
        let original = store.upsert_note(note(Provenance::Ai)).unwrap();
        let db = raw_db(&dir.path().join("knowledge.sqlite"));
        db.connection()
            .execute(
                "UPDATE notes SET provenance=?1, read_only=?2 WHERE id=?3",
                noko_sqlitex::turso::params!["\"System\"", read_only, original.id.0.to_string()],
            )
            .unwrap();
        assert_eq!(
            store.distill_into_category(request(source)).unwrap(),
            DistillOutcome::SkippedProtected(original.id)
        );
        assert_link(&dir, original.id, source);
    }
}
#[test]
fn distill_title_is_capped_on_character_boundary() {
    let (_dir, store) = setup();
    let source = archive(&store);
    let mut req = request(source);
    req.title = format!("{}é", "a".repeat(199));
    let DistillOutcome::Created(id) = store.distill_into_category(req).unwrap() else {
        panic!("expected creation")
    };
    assert_eq!(store.get_note(id).unwrap().unwrap().title, "a".repeat(199));
}

#[test]
fn reserved_owner_topic_is_rejected_for_archive_and_distill() {
    let (_dir, store) = setup();
    let source = archive(&store);
    let mut req = request(source);
    req.topic = Some("owner:local".into());
    assert!(matches!(
        store.distill_into_category(req),
        Err(KnowledgeError::Invalid(_))
    ));
    let result = store.archive_chat_log(ChatLogArchive {
        library: "lib".into(),
        notebook: "book".into(),
        thread_ref: "reserved".into(),
        topic: Some("owner:local".into()),
        transcript: vec!["human: hello".into()],
        linked_artifact_refs: vec![],
    });
    assert!(matches!(result, Err(KnowledgeError::Invalid(_))));
}

#[test]
fn concurrent_store_handles_persist_upserts_and_distillations() {
    let (dir, first) = setup();
    let source = archive(&first);
    let root_path = dir.path().canonicalize().unwrap();
    let second = SqliteKnowledgeStore::open(
        root_path.join("knowledge.sqlite"),
        Root::open(&root_path, true, None).unwrap(),
        Redactor::new(),
        Arc::new(SystemClock),
    )
    .unwrap();
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let workers: Vec<_> = [first, second]
        .into_iter()
        .enumerate()
        .map(|(worker, store)| {
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                barrier.wait();
                for n in 0..20 {
                    let mut input = note(Provenance::Ai);
                    input.body_markdown = format!("# Upsert {worker}-{n}\ncontent");
                    store.upsert_note(input).unwrap();
                    let mut input = request(source);
                    input.title = format!("Distill {worker}-{n}");
                    input.body_markdown = format!("# Distill {worker}-{n}\ncontent");
                    store.distill_into_category(input).unwrap();
                }
                store
            })
        })
        .collect();
    let stores: Vec<_> = workers
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    assert_eq!(stores[0].list_notes().unwrap().len(), 81);
}

/// Opens the store file through the Turso facade (shares the live in-process database).
fn raw_db(path: &std::path::Path) -> noko_sqlitex::turso::Database {
    noko_sqlitex::turso::Database::open(
        path,
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &noko_sqlitex::turso::SqliteOptions {
            require_jsonb: false,
            ..noko_sqlitex::turso::SqliteOptions::default()
        },
        Default::default(),
    )
    .unwrap()
}
