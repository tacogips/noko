use crate::{KnowledgeError, Result};
use noko_sqlitex::turso::{
    Connection, Database, OpenMode, SqliteOptions, SqlitexError, TransactionBehavior,
};
use std::{path::Path, sync::Mutex, time::Duration};

/// Current knowledge schema version.
const SCHEMA_VERSION: u32 = 1;
/// Bounded retries for a stale schema observed right after `BEGIN`.
const SCHEMA_RETRIES: usize = 3;

/// Serializes in-process opens: two connections initializing a fresh file can
/// race Turso's page-1 allocation, so creation and schema setup run one at a time.
static OPEN_GUARD: Mutex<()> = Mutex::new(());

fn options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: true,
        enable_foreign_keys: true,
        busy_timeout: Duration::from_secs(5),
        require_jsonb: false,
        nofollow: true,
        multiprocess_wal: true,
        max_supported_version: Some(SCHEMA_VERSION),
        ..SqliteOptions::default()
    }
}

/// Opens (creating when absent) and initializes the knowledge database.
///
/// A future schema version is refused before any mutation. A schema change by
/// another process during initialization retries the whole open.
pub(crate) fn open(path: &Path) -> Result<Database> {
    let _guard = OPEN_GUARD
        .lock()
        .map_err(|_| KnowledgeError::LockPoisoned)?;
    let mut last = None;
    for _ in 0..SCHEMA_RETRIES {
        let attempt = Database::open(
            path,
            OpenMode::ReadWriteCreate,
            &options(),
            Default::default(),
        )
        .map_err(map_open_error)
        .and_then(|mut db| initialize(&mut db).map(|()| db));
        match attempt {
            Err(KnowledgeError::Database(SqlitexError::SchemaChanged)) => {
                last = Some(SqlitexError::SchemaChanged);
            }
            other => return other,
        }
    }
    Err(last.unwrap_or(SqlitexError::SchemaChanged).into())
}

fn map_open_error(error: SqlitexError) -> KnowledgeError {
    match error {
        SqlitexError::FutureSchemaVersion { .. } => {
            KnowledgeError::Invalid("unsupported schema version")
        }
        other => other.into(),
    }
}

/// Runs `f` inside one transaction, committing on success and rolling back on error.
///
/// Turso fails statements inside an explicit transaction when another
/// connection changed the schema, so the schema is probed right after `BEGIN`;
/// a stale schema rolls back the empty transaction and retries (bounded). A
/// schema change while `f` runs still fails closed.
pub(crate) fn write<T>(
    db: &mut Database,
    behavior: TransactionBehavior,
    f: impl FnOnce(&Connection) -> Result<T>,
) -> Result<T> {
    let conn = db.connection_mut();
    let mut attempts = 0;
    loop {
        let tx = conn.transaction_with_behavior(behavior)?;
        match tx.query_row("SELECT count(*) FROM sqlite_schema", (), |r| {
            r.get::<_, i64>(0)
        }) {
            Ok(_) => {
                let value = f(tx.connection())?;
                tx.commit()?;
                return Ok(value);
            }
            Err(SqlitexError::SchemaChanged) if attempts + 1 < SCHEMA_RETRIES => {
                attempts += 1;
                drop(tx);
                // Reparse the schema in autocommit before beginning again.
                conn.query_row("SELECT count(*) FROM sqlite_schema", (), |r| {
                    r.get::<_, i64>(0)
                })?;
            }
            Err(error) => return Err(error.into()),
        }
    }
}

fn initialize(db: &mut Database) -> Result<()> {
    let version = db.user_version()?;
    if version > SCHEMA_VERSION {
        return Err(KnowledgeError::Invalid("unsupported schema version"));
    }
    if version == SCHEMA_VERSION {
        return Ok(());
    }
    write(db, TransactionBehavior::Immediate, |c| {
        // Recheck under the write lock: a concurrent opener may have finished first.
        let version: u32 = c.pragma_query_value(None, "user_version", |r| r.get(0))?;
        if version == SCHEMA_VERSION {
            return Ok(());
        }
        c.execute_batch(DDL)?;
        c.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        Ok(())
    })
}

const DDL: &str = "CREATE TABLE IF NOT EXISTS libraries(name TEXT PRIMARY KEY);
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
 CREATE TRIGGER IF NOT EXISTS tags_immutable_update BEFORE UPDATE ON note_tags WHEN EXISTS(SELECT 1 FROM notes WHERE id=OLD.note_id AND read_only=1) OR EXISTS(SELECT 1 FROM notes WHERE id=NEW.note_id AND read_only=1) BEGIN SELECT RAISE(ABORT,'read-only note'); END;";
