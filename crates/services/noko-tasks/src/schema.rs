use crate::TaskError;
use noko_sqlitex::{Database, TransactionBehavior};
pub(crate) fn initialize(db: &mut Database) -> Result<(), TaskError> {
    db.with_transaction(TransactionBehavior::Immediate, |tx| {
        let version: i64 = tx.connection().pragma_query_value(None, "user_version", |row| row.get(0))?;
        tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS topics(topic_id TEXT PRIMARY KEY, config_json TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_items(id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL, revision INTEGER NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS work_item_edges(parent_id TEXT NOT NULL REFERENCES work_items(id), child_id TEXT NOT NULL REFERENCES work_items(id), is_primary INTEGER NOT NULL, position INTEGER NOT NULL, PRIMARY KEY(parent_id, child_id));
CREATE UNIQUE INDEX IF NOT EXISTS one_primary_parent ON work_item_edges(child_id) WHERE is_primary = 1;
CREATE TABLE IF NOT EXISTS comments(id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES work_items(id), parent_comment_id TEXT REFERENCES comments(id), body TEXT NOT NULL, created_at TEXT NOT NULL, promoted_item_id TEXT REFERENCES work_items(id));
CREATE TABLE IF NOT EXISTS item_links(item_id TEXT NOT NULL REFERENCES work_items(id), link_kind TEXT NOT NULL CHECK(link_kind IN ('drone','note')), target_id TEXT NOT NULL, PRIMARY KEY(item_id, link_kind, target_id));
CREATE TABLE IF NOT EXISTS pending_review_times(item_id TEXT PRIMARY KEY REFERENCES work_items(id) ON DELETE CASCADE, entered_at TEXT NOT NULL);
CREATE TRIGGER IF NOT EXISTS pending_review_enter AFTER UPDATE OF status ON work_items WHEN NEW.status = '\"PendingReview\"' AND OLD.status <> NEW.status BEGIN INSERT OR REPLACE INTO pending_review_times(item_id,entered_at) VALUES(NEW.id,NEW.updated_at); END;
CREATE TRIGGER IF NOT EXISTS pending_review_leave AFTER UPDATE OF status ON work_items WHEN OLD.status = '\"PendingReview\"' AND NEW.status <> OLD.status BEGIN DELETE FROM pending_review_times WHERE item_id=NEW.id; END;
CREATE TRIGGER IF NOT EXISTS pending_review_insert AFTER INSERT ON work_items WHEN NEW.status = '\"PendingReview\"' BEGIN INSERT INTO pending_review_times(item_id,entered_at) VALUES(NEW.id,NEW.updated_at); END;
INSERT OR IGNORE INTO pending_review_times(item_id,entered_at) SELECT id,created_at FROM work_items WHERE status='\"PendingReview\"';
")?;
        if version < 2 {
            tx.connection().execute_batch(include_str!("change_log.sql"))?;
        }
        if version < 3 {
            tx.connection().execute_batch("ALTER TABLE work_items ADD COLUMN topic_config_id TEXT REFERENCES topics(topic_id); PRAGMA user_version = 3;")?;
        }
        if version < 4 {
            tx.connection().execute_batch(r#"UPDATE work_items SET topic_config_id = NULL
WHERE kind = '"Topic"' AND topic_config_id IS NOT NULL AND id NOT IN
(SELECT id FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY topic_config_id ORDER BY created_at, id) AS n FROM work_items WHERE kind = '"Topic"' AND topic_config_id IS NOT NULL) WHERE n = 1);
CREATE UNIQUE INDEX topic_anchor_unique ON work_items(topic_config_id) WHERE kind = '"Topic"' AND topic_config_id IS NOT NULL;
PRAGMA user_version = 4;"#)?;
        }
        if version < 5 {
            tx.connection().execute_batch("ALTER TABLE topics ADD COLUMN revision INTEGER NOT NULL DEFAULT 0; PRAGMA user_version = 5;")?;
        }
        if version < 6 {
            tx.connection().execute_batch(include_str!("autonomous.sql"))?;
        }
        if version < 7 {
            tx.connection().execute_batch(r#"UPDATE work_items SET status='"PendingReview"' WHERE status IN ('"Review"', 'review');
ALTER TABLE autonomous_tasks ADD COLUMN reviewer TEXT;
ALTER TABLE autonomous_tasks ADD COLUMN review_lease_until INTEGER;
ALTER TABLE autonomous_tasks ADD COLUMN approval_digest TEXT;
CREATE TABLE merge_intents(topic TEXT PRIMARY KEY, item_id TEXT NOT NULL UNIQUE REFERENCES autonomous_tasks(item_id), epoch INTEGER NOT NULL, base_sha TEXT NOT NULL, candidate_sha TEXT NOT NULL, patch_matches_reviewed INTEGER NOT NULL);
PRAGMA user_version = 7;"#)?;
        }
        if version < 8 {
            tx.connection().execute_batch("ALTER TABLE autonomous_tasks ADD COLUMN discovery_excerpt TEXT; PRAGMA user_version = 8;")?;
        }
        if version < 9 {
            tx.connection().execute_batch("CREATE TABLE dispatch_intents(item_id TEXT PRIMARY KEY REFERENCES autonomous_tasks(item_id), topic TEXT NOT NULL, drone TEXT NOT NULL, epoch INTEGER NOT NULL, state TEXT NOT NULL CHECK(state IN ('pending','dispatched'))); PRAGMA user_version = 9;")?;
        }
        if version < 10 {
            tx.connection().execute_batch("CREATE TABLE integration_state(topic TEXT PRIMARY KEY REFERENCES topics(topic_id), red INTEGER NOT NULL DEFAULT 0, last_green_sha TEXT, pending_sha TEXT); PRAGMA user_version = 10;")?;
        }
        if version < 11 {
            tx.connection().execute_batch("CREATE TABLE topic_outbox_fences(topic TEXT NOT NULL, item_id TEXT NOT NULL, epoch INTEGER NOT NULL, PRIMARY KEY(topic, item_id)); PRAGMA user_version = 11;")?;
        }
        if version < 12 {
            tx.connection().execute_batch("CREATE TABLE topic_outbox_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, topic TEXT NOT NULL, item_id TEXT NOT NULL, epoch INTEGER NOT NULL, payload TEXT NOT NULL); PRAGMA user_version = 12;")?;
        }
        if version < 13 {
            tx.connection().execute_batch("CREATE TABLE review_submission_receipts(item_id TEXT NOT NULL REFERENCES autonomous_tasks(item_id) ON DELETE CASCADE, epoch INTEGER NOT NULL, drone TEXT NOT NULL, head_sha TEXT NOT NULL, PRIMARY KEY(item_id, epoch)); INSERT INTO review_submission_receipts(item_id, epoch, drone, head_sha) SELECT a.item_id, a.epoch, a.author, a.head_sha FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.author IS NOT NULL AND a.head_sha IS NOT NULL AND a.drone IS NULL AND a.dispatch_state IS NULL AND w.status IN ('\"PendingReview\"','\"ApprovedForMerge\"','\"VerifyingIntegration\"','\"Done\"'); PRAGMA user_version = 13;")?;
        }
        // Idempotent, runs on every read-write open and leaves `user_version` untouched so
        // older binaries (max supported version 13) keep opening the database.
        tx.connection().execute_batch("CREATE INDEX IF NOT EXISTS comments_by_item ON comments(item_id, created_at, id); CREATE INDEX IF NOT EXISTS autonomous_tasks_by_topic ON autonomous_tasks(topic); CREATE INDEX IF NOT EXISTS autonomous_tasks_by_repo ON autonomous_tasks(repo_id);")?;
        Ok(())
    })
}
