use noko_clock::SystemClock;
use noko_fsafe::Root;
use noko_knowledge::{
    KnowledgeError, KnowledgeStore, Provenance, SqliteKnowledgeStore, UpsertNote,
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
    let mut redactor = Redactor::new();
    redactor.register_secret("synthetic-secret");
    let store = SqliteKnowledgeStore::open(
        path.join("knowledge.sqlite"),
        root,
        redactor,
        Arc::new(SystemClock),
    )
    .unwrap();
    (dir, store)
}

fn note(body: &str, provenance: Provenance) -> UpsertNote {
    UpsertNote {
        id: None,
        library: "lib".into(),
        notebook: "book".into(),
        body_markdown: body.into(),
        provenance,
        tags: vec![],
        topic: None,
        expected_revision: None,
        actor: provenance,
        human_override: false,
    }
}

#[test]
fn title_from_first_heading() {
    let (_dir, store) = setup();
    let record = store
        .upsert_note(note("Intro\n# First heading\n# Later", Provenance::Human))
        .unwrap();
    assert_eq!(record.title, "First heading");
    let record = store
        .upsert_note(note("\nFirst line\nsecond", Provenance::Human))
        .unwrap();
    assert_eq!(record.title, "First line");
    let record = store
        .upsert_note(note(&"é".repeat(101), Provenance::Human))
        .unwrap();
    assert_eq!(record.title.len(), 200);
}

#[test]
fn reserved_owner_topics_are_rejected() {
    let (_dir, store) = setup();
    for topic in ["owner:local", "owner:other"] {
        let mut input = note("private", Provenance::Human);
        input.topic = Some(topic.into());
        assert!(matches!(
            store.upsert_note(input),
            Err(KnowledgeError::Invalid(_))
        ));
    }
    assert!(store.list_notes().unwrap().is_empty());
}

#[test]
fn body_is_redacted_before_write() {
    let (dir, store) = setup();
    let record = store
        .upsert_note(note("# Title\nsynthetic-secret", Provenance::Human))
        .unwrap();
    assert_eq!(record.body_markdown, "# Title\n[REDACTED]");
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    let body: String = db
        .connection()
        .query_row(
            "SELECT body_markdown FROM notes WHERE id=?1",
            noko_sqlitex::turso::params![record.id.0.to_string()],
            |r| r.get(0),
        )
        .unwrap();
    assert!(!body.contains("synthetic-secret"));
}

#[test]
fn stale_revision_rejected() {
    let (_dir, store) = setup();
    let original = store
        .upsert_note(note("# Original", Provenance::Human))
        .unwrap();
    let mut update = note("# Changed", Provenance::Human);
    update.id = Some(original.id);
    update.expected_revision = Some(original.revision + 1);
    let changes = store.changes_since(0, 100).unwrap();
    let mut missing = update.clone();
    missing.expected_revision = None;
    assert!(matches!(
        store.upsert_note(missing),
        Err(KnowledgeError::StaleRevision)
    ));
    assert!(matches!(
        store.delete_note(original.id, None, Provenance::Human, false),
        Err(KnowledgeError::StaleRevision)
    ));
    assert!(matches!(
        store.upsert_note(update),
        Err(KnowledgeError::StaleRevision)
    ));
    assert!(matches!(
        store.delete_note(
            original.id,
            Some(original.revision + 1),
            Provenance::Human,
            false
        ),
        Err(KnowledgeError::StaleRevision)
    ));
    assert_eq!(store.get_note(original.id).unwrap(), Some(original));
    assert_eq!(store.changes_since(0, 100).unwrap(), changes);
}

#[test]
fn ai_cannot_mutate_human_note() {
    let (_dir, store) = setup();
    let original = store
        .upsert_note(note("# Human", Provenance::Human))
        .unwrap();
    let mut update = note("# AI", Provenance::Ai);
    update.id = Some(original.id);
    update.expected_revision = Some(original.revision);
    assert!(matches!(
        store.upsert_note(update),
        Err(KnowledgeError::Protected)
    ));
    assert!(matches!(
        store.delete_note(original.id, Some(original.revision), Provenance::Ai, false),
        Err(KnowledgeError::Protected)
    ));
    assert!(matches!(
        store.delete_note(
            original.id,
            Some(original.revision),
            Provenance::System,
            false
        ),
        Err(KnowledgeError::Protected)
    ));
    assert_eq!(store.get_note(original.id).unwrap(), Some(original));
}

#[test]
fn human_override_requires_human_actor() {
    let (_dir, store) = setup();
    for actor in [Provenance::Ai, Provenance::System] {
        let mut input = note("# Invalid override", actor);
        input.human_override = true;
        assert!(matches!(
            store.upsert_note(input),
            Err(KnowledgeError::Invalid("override requires human actor"))
        ));
    }
    assert!(store.changes_since(0, 100).unwrap().is_empty());
}

#[test]
fn change_log_monotonic() {
    let (_dir, store) = setup();
    let original = store
        .upsert_note(note("# First", Provenance::Human))
        .unwrap();
    let mut update = note("# Updated", Provenance::Human);
    update.id = Some(original.id);
    update.expected_revision = Some(original.revision);
    let updated = store.upsert_note(update).unwrap();
    store
        .delete_note(updated.id, Some(updated.revision), Provenance::Human, false)
        .unwrap();
    let changes = store.changes_since(0, 100).unwrap();
    assert_eq!(changes.len(), 5);
    assert_eq!(changes[0].entity_kind, "library");
    assert_eq!(changes[1].entity_kind, "notebook");
    assert!(changes.windows(2).all(|pair| pair[0].seq < pair[1].seq));
    assert_eq!(
        store.changes_since(changes[0].seq, 100).unwrap(),
        changes[1..]
    );
}

#[test]
fn provenance_and_custom_tags_are_validated() {
    use noko_knowledge::TagClass;
    let (_dir, store) = setup();
    for class in [String::new(), "a".repeat(65), "Upper".into()] {
        let mut input = note("# Invalid", Provenance::Ai);
        input.tags.push((TagClass::Custom(class), "v".into()));
        assert!(matches!(
            store.upsert_note(input),
            Err(KnowledgeError::Invalid("custom tag class"))
        ));
    }
    let mut forged = note("# Forged", Provenance::Human);
    forged.actor = Provenance::Ai;
    assert!(matches!(
        store.upsert_note(forged),
        Err(KnowledgeError::Invalid("invalid creation provenance"))
    ));
    assert!(matches!(
        store.upsert_note(note("# System", Provenance::System)),
        Err(KnowledgeError::Invalid("invalid creation provenance"))
    ));
    let original = store.upsert_note(note("# AI", Provenance::Ai)).unwrap();
    let mut update = note("# Update", Provenance::Human);
    update.actor = Provenance::Ai;
    update.id = Some(original.id);
    update.expected_revision = Some(original.revision);
    assert_eq!(
        store.upsert_note(update).unwrap().provenance,
        Provenance::Ai
    );
}

#[test]
fn delete_records_cascaded_link_change() {
    let (_dir, store) = setup();
    let first = store
        .upsert_note(note("# First", Provenance::Human))
        .unwrap();
    let second = store
        .upsert_note(note("# Second", Provenance::Human))
        .unwrap();
    store.add_link(first.id, second.id, "link").unwrap();
    let before = store.changes_since(0, 100).unwrap().last().unwrap().seq;
    store
        .delete_note(first.id, Some(first.revision), Provenance::Human, false)
        .unwrap();
    let changes = store.changes_since(before, 100).unwrap();
    assert_eq!(changes.len(), 2);
    assert_eq!(
        (&*changes[0].entity_kind, &*changes[0].op),
        ("link", "delete")
    );
    assert_eq!(
        changes[0].entity_id,
        format!("{}:{}", first.id.0, second.id.0)
    );
    assert_eq!(
        (&*changes[1].entity_kind, &*changes[1].op),
        ("note", "delete")
    );
}

#[test]
fn reads_outgoing_note_links() {
    let (_dir, store) = setup();
    let a = store.upsert_note(note("a", Provenance::Human)).unwrap();
    let b = store.upsert_note(note("b", Provenance::Human)).unwrap();
    store.add_link(a.id, b.id, "derived-from").unwrap();
    let links = store.list_note_links(a.id).unwrap();
    assert_eq!(links.len(), 1);
    assert_eq!(
        (links[0].src, links[0].dst, links[0].kind.as_str()),
        (a.id, b.id, "derived-from")
    );
    assert!(store.list_note_links(b.id).unwrap().is_empty());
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

/// Snapshot of every file in `dir` (name -> bytes), excluding Turso's `-tshm`
/// shared-memory sidecar whose bytes are coordination state, not content.
fn dir_bytes(dir: &std::path::Path) -> std::collections::BTreeMap<String, Vec<u8>> {
    std::fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap())
        .filter(|entry| entry.file_type().unwrap().is_file())
        .map(|entry| entry.file_name().into_string().unwrap())
        .map(|name| {
            let bytes = if name.ends_with("-tshm") {
                Vec::new()
            } else {
                std::fs::read(dir.join(&name)).unwrap()
            };
            (name, bytes)
        })
        .collect()
}

#[test]
fn strict_read_only_inspection_does_not_mutate_store_files() {
    use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
    let (dir, store) = setup();
    store
        .upsert_note(note("# Inspect\nbody", Provenance::Human))
        .unwrap();
    drop(store);
    let before = dir_bytes(dir.path());
    let db = Database::open(
        &dir.path().join("knowledge.sqlite"),
        OpenMode::StrictReadOnly,
        &SqliteOptions {
            require_jsonb: false,
            ..SqliteOptions::read_only_default()
        },
        Default::default(),
    )
    .unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT count(*) FROM notes", (), |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
    assert!(
        db.connection().execute("DELETE FROM notes", ()).is_err(),
        "read-only inspection must reject writes"
    );
    drop(db);
    assert_eq!(dir_bytes(dir.path()), before);
}

#[test]
fn future_schema_version_is_refused_without_mutation() {
    let (dir, store) = setup();
    drop(store);
    let path = dir.path().join("knowledge.sqlite");
    {
        let db = raw_db(&path);
        db.connection()
            .pragma_update(None, "user_version", 2_u32)
            .unwrap();
        db.connection()
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")
            .unwrap();
    }
    let before = dir_bytes(dir.path());
    let canonical = dir.path().canonicalize().unwrap();
    let result = SqliteKnowledgeStore::open(
        canonical.join("knowledge.sqlite"),
        Root::open(&canonical, true, None).unwrap(),
        Redactor::new(),
        Arc::new(SystemClock),
    );
    assert!(
        matches!(
            result,
            Err(KnowledgeError::Invalid("unsupported schema version"))
        ),
        "{:?}",
        result.err()
    );
    assert_eq!(dir_bytes(dir.path()), before);
}
