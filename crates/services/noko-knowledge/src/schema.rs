use crate::{KnowledgeError, Result};
use rusqlite::Connection;
pub(crate) fn initialize(c: &Connection) -> Result<()> {
    let version: u32 = c.pragma_query_value(None, "user_version", |r| r.get(0))?;
    if version > 1 {
        return Err(KnowledgeError::Invalid("unsupported schema version"));
    }
    c.execute_batch("BEGIN IMMEDIATE;
 CREATE TABLE IF NOT EXISTS libraries(name TEXT PRIMARY KEY);
 CREATE TABLE IF NOT EXISTS notebooks(library TEXT NOT NULL REFERENCES libraries(name), name TEXT NOT NULL, PRIMARY KEY(library,name));
 CREATE TABLE IF NOT EXISTS notes(id TEXT PRIMARY KEY, library TEXT NOT NULL, notebook TEXT NOT NULL, title TEXT NOT NULL, slug TEXT NOT NULL, body_markdown TEXT NOT NULL, provenance TEXT NOT NULL, read_only INTEGER NOT NULL, category TEXT NOT NULL, revision INTEGER NOT NULL, topic TEXT, FOREIGN KEY(library,notebook) REFERENCES notebooks(library,name));
 CREATE INDEX IF NOT EXISTS notes_lookup_key ON notes(library,notebook,topic,slug,category);
 CREATE TABLE IF NOT EXISTS note_tags(note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE, class TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(note_id,class,value));
 CREATE TABLE IF NOT EXISTS note_links(src TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE, dst TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE, kind TEXT NOT NULL CHECK(kind IN ('link','derived-from')), PRIMARY KEY(src,dst,kind));
 CREATE INDEX IF NOT EXISTS note_links_by_dst ON note_links(dst);
 CREATE TABLE IF NOT EXISTS attachments(sha256 TEXT PRIMARY KEY, size INTEGER NOT NULL, media_type TEXT NOT NULL);
 CREATE TABLE IF NOT EXISTS note_attachments(note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE, sha256 TEXT NOT NULL REFERENCES attachments(sha256), PRIMARY KEY(note_id,sha256));
 CREATE TABLE IF NOT EXISTS change_log(seq INTEGER PRIMARY KEY AUTOINCREMENT, entity_kind TEXT NOT NULL, entity_id TEXT NOT NULL, op TEXT NOT NULL, at TEXT NOT NULL);
 CREATE TRIGGER IF NOT EXISTS notes_immutable_replace BEFORE INSERT ON notes WHEN EXISTS(SELECT 1 FROM notes WHERE id=NEW.id AND read_only=1) BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 CREATE TRIGGER IF NOT EXISTS notes_immutable_update BEFORE UPDATE ON notes WHEN OLD.read_only=1 BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 CREATE TRIGGER IF NOT EXISTS notes_immutable_delete BEFORE DELETE ON notes WHEN OLD.read_only=1 BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 CREATE TRIGGER IF NOT EXISTS tags_immutable_insert BEFORE INSERT ON note_tags WHEN EXISTS(SELECT 1 FROM notes WHERE id=NEW.note_id AND read_only=1) BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 CREATE TRIGGER IF NOT EXISTS tags_immutable_delete BEFORE DELETE ON note_tags WHEN EXISTS(SELECT 1 FROM notes WHERE id=OLD.note_id AND read_only=1) BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 CREATE TRIGGER IF NOT EXISTS tags_immutable_update BEFORE UPDATE ON note_tags WHEN EXISTS(SELECT 1 FROM notes WHERE id=OLD.note_id AND read_only=1) OR EXISTS(SELECT 1 FROM notes WHERE id=NEW.note_id AND read_only=1) BEGIN SELECT RAISE(ABORT,'read-only note'); END;
 PRAGMA user_version=1; COMMIT;")?;
    Ok(())
}
