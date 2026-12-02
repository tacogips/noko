use crate::TaskError;
use noko_sqlitex::{Database, TransactionBehavior};
pub(crate) fn initialize(db: &mut Database) -> Result<(), TaskError> {
    let version: i64 = db
        .connection()
        .pragma_query_value(None, "user_version", |row| row.get(0))?;
    db.with_transaction(TransactionBehavior::Immediate, |tx| {
        tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS topics(topic_id TEXT PRIMARY KEY, config_json TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_items(id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL, revision INTEGER NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_item_edges(parent_id TEXT NOT NULL REFERENCES work_items(id), child_id TEXT NOT NULL REFERENCES work_items(id), is_primary INTEGER NOT NULL, position INTEGER NOT NULL, PRIMARY KEY(parent_id, child_id));
CREATE UNIQUE INDEX IF NOT EXISTS one_primary_parent ON work_item_edges(child_id) WHERE is_primary = 1;
CREATE TABLE IF NOT EXISTS comments(id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES work_items(id), parent_comment_id TEXT REFERENCES comments(id), body TEXT NOT NULL, created_at TEXT NOT NULL, promoted_item_id TEXT REFERENCES work_items(id));
CREATE TABLE IF NOT EXISTS item_links(item_id TEXT NOT NULL REFERENCES work_items(id), link_kind TEXT NOT NULL CHECK(link_kind IN ('drone','note')), target_id TEXT NOT NULL, PRIMARY KEY(item_id, link_kind, target_id));
")?;
        if version < 2 {
            tx.connection().execute_batch(include_str!("change_log.sql"))?;
        }
        if version < 3 {
            tx.connection().execute_batch("ALTER TABLE work_items ADD COLUMN topic_config_id TEXT REFERENCES topics(topic_id); PRAGMA user_version = 3;")?;
        }
        Ok(())
    })
}
