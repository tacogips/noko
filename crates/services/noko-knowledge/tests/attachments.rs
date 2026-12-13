use noko_clock::SystemClock;
use noko_fsafe::Root;
use noko_knowledge::{KnowledgeError, KnowledgeStore, SqliteKnowledgeStore};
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
#[test]
fn attachment_dedup_by_sha256() {
    let (dir, store) = setup();
    let hash = store.attach(b"hello", "text/plain").unwrap();
    assert_eq!(
        hash,
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    );
    assert_eq!(store.attach(b"hello", "text/plain").unwrap(), hash);
    assert_eq!(
        std::fs::read(dir.path().join("attachments").join(&hash)).unwrap(),
        b"hello"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(dir.path().join("attachments").join(&hash))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    let count: u32 = db
        .connection()
        .query_row("SELECT count(*) FROM attachments", (), |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
    assert_eq!(store.changes_since(0, 100).unwrap().len(), 1);
}
#[cfg(unix)]
#[test]
fn attachment_rejects_symlinked_root() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let real = tempfile::tempdir().unwrap();
    symlink(real.path(), dir.path().join("attachments")).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let root = Root::open(&path, true, None).unwrap();
    assert!(matches!(
        SqliteKnowledgeStore::open(
            path.join("knowledge.sqlite"),
            root,
            Redactor::new(),
            Arc::new(SystemClock)
        ),
        Err(KnowledgeError::Filesystem(_))
    ));
    assert_eq!(std::fs::read_dir(real.path()).unwrap().count(), 0);
}
#[test]
fn attachment_size_cap() {
    let (dir, store) = setup();
    assert!(matches!(
        store.attach(&vec![0; 32 * 1024 * 1024 + 1], "application/octet-stream"),
        Err(KnowledgeError::Invalid("attachment too large"))
    ));
    assert_eq!(
        std::fs::read_dir(dir.path().join("attachments"))
            .unwrap()
            .count(),
        0
    );
    assert!(store.changes_since(0, 100).unwrap().is_empty());
}

#[test]
fn note_attachment_is_idempotent_and_protected() {
    use noko_knowledge::{ChatLogArchive, Provenance, UpsertNote};
    let (dir, store) = setup();
    let note = store
        .upsert_note(UpsertNote {
            id: None,
            library: "lib".into(),
            notebook: "book".into(),
            body_markdown: "hello".into(),
            provenance: Provenance::Human,
            tags: vec![],
            topic: None,
            expected_revision: None,
            actor: Provenance::Human,
            human_override: false,
        })
        .unwrap();
    assert!(matches!(
        store.attach_to_note(note.id, b"secret", "text/plain", Provenance::Ai),
        Err(KnowledgeError::Protected)
    ));
    let hash = store
        .attach_to_note(note.id, b"hello", "text/plain", Provenance::Human)
        .unwrap();
    let changes = store.changes_since(0, 100).unwrap().len();
    assert_eq!(
        store
            .attach_to_note(note.id, b"hello", "text/plain", Provenance::Human)
            .unwrap(),
        hash
    );
    assert_eq!(store.changes_since(0, 100).unwrap().len(), changes);
    let db = raw_db(&dir.path().join("knowledge.sqlite"));
    let count: u32 = db
        .connection()
        .query_row("SELECT count(*) FROM note_attachments", (), |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
    let chat = store
        .archive_chat_log(ChatLogArchive {
            library: "lib".into(),
            notebook: "book".into(),
            thread_ref: "thread".into(),
            topic: None,
            transcript: vec!["hello".into()],
            linked_artifact_refs: vec![],
        })
        .unwrap();
    assert!(matches!(
        store.attach_to_note(chat, b"secret", "text/plain", Provenance::Human),
        Err(KnowledgeError::Protected)
    ));
    assert_eq!(
        std::fs::read_dir(dir.path().join("attachments"))
            .unwrap()
            .count(),
        1
    );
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
