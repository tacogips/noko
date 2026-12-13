#![allow(dead_code)]

use noko_knowledge::{
    Change, ChatLogArchive, DistillOutcome, DistillRequest, KnowledgeStore, NoteId, NoteRecord,
    Provenance, UpsertNote,
};
pub struct EmptyKnowledge;
impl KnowledgeStore for EmptyKnowledge {
    fn upsert_note(&self, _: UpsertNote) -> noko_knowledge::Result<NoteRecord> {
        unimplemented!()
    }
    fn get_note(&self, _: NoteId) -> noko_knowledge::Result<Option<NoteRecord>> {
        unimplemented!()
    }
    fn list_notes(&self) -> noko_knowledge::Result<Vec<NoteRecord>> {
        Ok(vec![])
    }
    fn find_note_by_key(
        &self,
        _: &str,
        _: &str,
        _: Option<&str>,
        _: &str,
    ) -> noko_knowledge::Result<Option<NoteRecord>> {
        Ok(None)
    }
    fn delete_note(
        &self,
        _: NoteId,
        _: Option<u64>,
        _: Provenance,
        _: bool,
    ) -> noko_knowledge::Result<()> {
        unimplemented!()
    }
    fn list_note_links(&self, _: NoteId) -> noko_knowledge::Result<Vec<noko_knowledge::NoteLink>> {
        Ok(vec![])
    }
    fn add_link(&self, _: NoteId, _: NoteId, _: &str) -> noko_knowledge::Result<()> {
        unimplemented!()
    }
    fn attach(&self, _: &[u8], _: &str) -> noko_knowledge::Result<String> {
        unimplemented!()
    }
    fn attach_to_note(
        &self,
        _: NoteId,
        _: &[u8],
        _: &str,
        _: Provenance,
    ) -> noko_knowledge::Result<String> {
        unimplemented!()
    }
    fn archive_chat_log(&self, _: ChatLogArchive) -> noko_knowledge::Result<NoteId> {
        unimplemented!()
    }
    fn distill_into_category(&self, _: DistillRequest) -> noko_knowledge::Result<DistillOutcome> {
        unimplemented!()
    }
    fn changes_since(&self, _: u64, _: usize) -> noko_knowledge::Result<Vec<Change>> {
        Ok(vec![])
    }
}

pub fn knowledge_store() -> (tempfile::TempDir, noko_knowledge::SqliteKnowledgeStore) {
    use std::sync::Arc;
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = dir.path().canonicalize().unwrap();
    let root = noko_fsafe::Root::open(&path, true, None).unwrap();
    let store = noko_knowledge::SqliteKnowledgeStore::open(
        path.join("knowledge.sqlite"),
        root,
        noko_redact::Redactor::new(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    (dir, store)
}

pub fn note(text: &str, topic: Option<&str>) -> UpsertNote {
    UpsertNote {
        id: None,
        library: "library".into(),
        notebook: "notebook".into(),
        body_markdown: text.into(),
        provenance: Provenance::Human,
        tags: vec![(noko_knowledge::TagClass::Category, "reference".into())],
        topic: topic.map(str::to_owned),
        expected_revision: None,
        actor: Provenance::Human,
        human_override: false,
    }
}

/// Opens an existing database file writable through the Turso facade.
///
/// Foreign keys are off to match the raw fixture edits these tests perform.
pub fn open_rw(path: &std::path::Path) -> noko_sqlitex::turso::Database {
    noko_sqlitex::turso::Database::open(
        path,
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &noko_sqlitex::turso::SqliteOptions {
            require_jsonb: false,
            enable_foreign_keys: false,
            ..noko_sqlitex::turso::SqliteOptions::default()
        },
        Default::default(),
    )
    .unwrap()
}

/// Folds the WAL into the main file and closes, so peers (including
/// non-Turso engines) observe the edits without replaying Turso WAL frames.
pub fn checkpoint_and_close(db: noko_sqlitex::turso::Database) {
    let (busy, log, checkpointed): (i64, i64, i64) = db
        .connection()
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .unwrap();
    assert_eq!(busy, 0, "checkpoint blocked");
    assert_eq!(log, checkpointed, "checkpoint incomplete");
    drop(db);
}

/// Opens a database file for non-mutating inspection.
pub fn open_ro(path: &std::path::Path) -> noko_sqlitex::turso::Database {
    noko_sqlitex::turso::Database::open(
        path,
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions {
            require_jsonb: false,
            enable_foreign_keys: false,
            ..noko_sqlitex::turso::SqliteOptions::read_only_default()
        },
        Default::default(),
    )
    .unwrap()
}
