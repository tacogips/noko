//! Synchronous Turso-backed knowledge store.
mod attachments;
mod changes;
mod chatlog;
mod distill;
mod error;
mod model;
mod notes;
mod schema;
mod tags;
pub use error::{KnowledgeError, Result};
pub use model::*;

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn authorize(
        existing: &crate::NoteRecord,
        revision: Option<u64>,
        actor: crate::Provenance,
        human_override: bool,
    ) -> crate::Result<()> {
        crate::notes::authorize(existing, revision, actor, human_override)
    }
}
use noko_clock::Clock;
use noko_fsafe::Root;
use noko_redact::Redactor;
use noko_sqlitex::turso::{Database, OptionalExtension, TransactionBehavior, params};
use std::{
    path::Path,
    sync::{Arc, Mutex},
};

/// Return the key used by the knowledge store for a note title.
pub fn note_slug(title: &str) -> String {
    notes::slug(title)
}

pub struct SqliteKnowledgeStore {
    pub(crate) db: Mutex<Database>,
    pub(crate) root: Root,
    pub(crate) redactor: Redactor,
    pub(crate) clock: Arc<dyn Clock>,
}
impl SqliteKnowledgeStore {
    pub fn open(
        path: impl AsRef<Path>,
        root: Root,
        redactor: Redactor,
        clock: Arc<dyn Clock>,
    ) -> Result<Self> {
        root.require_identity()?;
        if root.stat_at("")?.info.mode & 0o777 != 0o700 {
            return Err(KnowledgeError::Invalid(
                "attachment root must have mode 0700",
            ));
        }
        let attachments = match root.open_dir("attachments") {
            Ok(dir) => dir,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                match root.mkdir_at("attachments", 0o700) {
                    Ok(()) | Err(noko_fsafe::FsafeError::AlreadyExists) => {}
                    Err(error) => return Err(error.into()),
                }
                root.open_dir("attachments")?
            }
            Err(error) => return Err(error.into()),
        };
        if attachments.stat_at("")?.info.mode & 0o777 != 0o700 {
            return Err(KnowledgeError::Invalid(
                "attachment directory must have mode 0700",
            ));
        }
        let db = schema::open(path.as_ref())?;
        Ok(Self {
            db: Mutex::new(db),
            root: attachments,
            redactor,
            clock,
        })
    }
    pub(crate) fn lock(&self) -> Result<std::sync::MutexGuard<'_, Database>> {
        self.db.lock().map_err(|_| KnowledgeError::LockPoisoned)
    }
}
pub trait KnowledgeStore {
    fn upsert_note(&self, note: UpsertNote) -> Result<NoteRecord>;
    fn get_note(&self, id: NoteId) -> Result<Option<NoteRecord>>;
    /// List current notes in stable ID order.
    fn list_notes(&self) -> Result<Vec<NoteRecord>>;
    /// Find a knowledge note by its indexed key.
    fn find_note_by_key(
        &self,
        library: &str,
        notebook: &str,
        topic: Option<&str>,
        slug: &str,
    ) -> Result<Option<NoteRecord>>;
    fn delete_note(
        &self,
        id: NoteId,
        expected_revision: Option<u64>,
        actor: Provenance,
        human_override: bool,
    ) -> Result<()>;
    fn list_note_links(&self, src: NoteId) -> Result<Vec<NoteLink>>;
    fn add_link(&self, src: NoteId, dst: NoteId, kind: &str) -> Result<()>;
    fn attach(&self, bytes: &[u8], media_type: &str) -> Result<String>;
    /// Associate a deduplicated attachment with a writable knowledge note.
    fn attach_to_note(
        &self,
        note: NoteId,
        bytes: &[u8],
        media_type: &str,
        actor: Provenance,
    ) -> Result<String>;
    fn archive_chat_log(&self, archive: ChatLogArchive) -> Result<NoteId>;
    fn distill_into_category(&self, request: DistillRequest) -> Result<DistillOutcome>;
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<Change>>;
}
impl KnowledgeStore for SqliteKnowledgeStore {
    fn upsert_note(&self, note: UpsertNote) -> Result<NoteRecord> {
        let body = self.redactor.redact_str(&note.body_markdown);
        let at = self.clock.now().to_rfc3339();
        let mut db = self.lock()?;
        schema::write(&mut db, TransactionBehavior::Immediate, |c| {
            notes::save(
                c,
                note,
                body,
                None,
                NoteCategory::Knowledge,
                false,
                &at,
                false,
            )
        })
    }
    fn get_note(&self, id: NoteId) -> Result<Option<NoteRecord>> {
        notes::get(self.lock()?.connection(), id)
    }
    fn list_notes(&self) -> Result<Vec<NoteRecord>> {
        let guard = self.lock()?;
        let db = guard.connection();
        let mut statement = db.prepare("SELECT id FROM notes ORDER BY id")?;
        let ids = statement
            .query_map((), |row| row.get::<_, String>(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        ids.into_iter()
            .map(|id| {
                let id = uuid::Uuid::parse_str(&id)
                    .map_err(|_| KnowledgeError::Invalid("invalid note id"))?;
                notes::get(db, NoteId(id))?.ok_or(KnowledgeError::NotFound)
            })
            .collect()
    }
    fn find_note_by_key(
        &self,
        library: &str,
        notebook: &str,
        topic: Option<&str>,
        slug: &str,
    ) -> Result<Option<NoteRecord>> {
        let guard = self.lock()?;
        let db = guard.connection();
        let id: Option<String> = db.query_row(
            "SELECT id FROM notes WHERE library=?1 AND notebook=?2 AND topic IS ?3 AND slug=?4 AND category=?5 ORDER BY rowid LIMIT 1",
            params![library, notebook, topic, slug, serde_json::to_string(&NoteCategory::Knowledge)?],
            |row| row.get(0),
        ).optional()?;
        id.map(|id| {
            let id = uuid::Uuid::parse_str(&id)
                .map_err(|_| KnowledgeError::Invalid("invalid note id"))?;
            notes::get(db, NoteId(id))?.ok_or(KnowledgeError::NotFound)
        })
        .transpose()
    }
    fn delete_note(
        &self,
        id: NoteId,
        expected_revision: Option<u64>,
        actor: Provenance,
        human_override: bool,
    ) -> Result<()> {
        let at = self.clock.now().to_rfc3339();
        let mut db = self.lock()?;
        schema::write(&mut db, TransactionBehavior::Immediate, |c| {
            let old = notes::get(c, id)?.ok_or(KnowledgeError::NotFound)?;
            notes::authorize(&old, expected_revision, actor, human_override)?;
            let links = {
                let mut stmt =
                    c.prepare("SELECT src,dst FROM note_links WHERE src=?1 OR dst=?1")?;
                let rows = stmt.query_map(params![id.0.to_string()], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                })?;
                rows.collect::<std::result::Result<Vec<_>, _>>()?
            };
            for (src, dst) in links {
                notes::change(c, "link", &format!("{src}:{dst}"), "delete", &at)?;
            }
            c.execute("DELETE FROM notes WHERE id=?1", params![id.0.to_string()])?;
            notes::change(c, "note", &id.0.to_string(), "delete", &at)
        })
    }
    fn list_note_links(&self, src: NoteId) -> Result<Vec<NoteLink>> {
        let guard = self.lock()?;
        let mut statement = guard
            .connection()
            .prepare("SELECT dst, kind FROM note_links WHERE src=?1 ORDER BY dst, kind")?;
        let rows = statement.query_map(params![src.0.to_string()], |row| {
            let value: String = row.get(0)?;
            let dst = uuid::Uuid::parse_str(&value).map_err(|error| {
                noko_sqlitex::turso::SqlitexError::FromSqlConversionFailure(error.to_string())
            })?;
            Ok(NoteLink {
                src,
                dst: NoteId(dst),
                kind: row.get(1)?,
            })
        })?;
        Ok(rows.collect::<std::result::Result<Vec<_>, _>>()?)
    }
    fn add_link(&self, src: NoteId, dst: NoteId, kind: &str) -> Result<()> {
        if kind != "link" && kind != "derived-from" {
            return Err(KnowledgeError::Invalid("link kind"));
        }
        let at = self.clock.now().to_rfc3339();
        let mut db = self.lock()?;
        schema::write(&mut db, TransactionBehavior::Immediate, |c| {
            if c.execute(
                "INSERT OR IGNORE INTO note_links(src,dst,kind) VALUES(?1,?2,?3)",
                params![src.0.to_string(), dst.0.to_string(), kind],
            )? > 0
            {
                notes::change(c, "link", &format!("{}:{}", src.0, dst.0), "create", &at)?;
            }
            Ok(())
        })
    }
    fn attach(&self, bytes: &[u8], media_type: &str) -> Result<String> {
        attachments::attach(self, bytes, media_type)
    }
    fn attach_to_note(
        &self,
        note: NoteId,
        bytes: &[u8],
        media_type: &str,
        actor: Provenance,
    ) -> Result<String> {
        let at = self.clock.now().to_rfc3339();
        let mut db = self.lock()?;
        schema::write(&mut db, TransactionBehavior::Immediate, |c| {
            let old = notes::get(c, note)?.ok_or(KnowledgeError::NotFound)?;
            if old.read_only
                || old.category == NoteCategory::ChatLog
                || (old.provenance == Provenance::Human && actor != Provenance::Human)
            {
                return Err(KnowledgeError::Protected);
            }
            let hash = attachments::attach_in_transaction(self, c, bytes, media_type)?;
            if c.execute(
                "INSERT OR IGNORE INTO note_attachments(note_id,sha256) VALUES(?1,?2)",
                params![note.0.to_string(), hash],
            )? > 0
            {
                notes::change(
                    c,
                    "note_attachment",
                    &format!("{}:{hash}", note.0),
                    "create",
                    &at,
                )?;
            }
            Ok(hash)
        })
    }
    fn archive_chat_log(&self, archive: ChatLogArchive) -> Result<NoteId> {
        chatlog::archive(self, archive)
    }
    fn distill_into_category(&self, request: DistillRequest) -> Result<DistillOutcome> {
        distill::distill(self, request)
    }
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<Change>> {
        changes::since(self.lock()?.connection(), seq, limit)
    }
}
