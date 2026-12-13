#![forbid(unsafe_code)]
//! Durable sync cursors. They are advanced only after the index commit succeeds.
use crate::error::{Result, SearchError};
use noko_sqlitex::turso::{
    Connection, Database, OpenMode, OptionalExtension, SqliteOptions, SqlitexError,
    TransactionBehavior, params,
};
use std::path::Path;
use std::sync::Mutex;

type SyncState = (String, u64, u32, String, String);

/// Bounded retries for a stale schema observed right after `BEGIN` or at open.
const SCHEMA_RETRIES: usize = 3;

/// Serializes in-process opens: two connections initializing a fresh file can
/// race Turso's page-1 allocation, so creation and schema setup run one at a time.
static OPEN_GUARD: Mutex<()> = Mutex::new(());

pub(crate) struct Watermark {
    db: Database,
}

fn options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: true,
        enable_foreign_keys: false,
        busy_timeout: std::time::Duration::from_secs(5),
        require_jsonb: false,
        nofollow: true,
        multiprocess_wal: true,
        ..SqliteOptions::default()
    }
}

/// Returns whether `error` means the file is not a usable SQLite database.
pub(crate) fn is_corrupt(error: &crate::error::SearchError) -> bool {
    match error {
        crate::error::SearchError::Sqlite(SqlitexError::Driver(message)) => {
            message.starts_with("Corrupt database") || message.starts_with("File is not a database")
        }
        _ => false,
    }
}

/// Sidecars Turso (and the retired engine) keep next to `sync.sqlite`.
pub(crate) const SIDECARS: [&str; 3] = ["sync.sqlite-wal", "sync.sqlite-shm", "sync.sqlite-tshm"];

/// Removes sidecars left by a previous `sync.sqlite` inode before a new
/// database is created at the same path.
///
/// When the main file is absent or zero-length, any `-wal`/`-shm`/`-tshm` next
/// to it belongs to a removed or renamed database; replaying those frames into
/// the new file would graft foreign pages onto it. The caller must hold the
/// exclusive `sync.lock`, so no peer is creating the database concurrently.
pub(crate) fn remove_orphan_sidecars(root: &noko_fsafe::Root, dir: &Path) -> Result<()> {
    let main = match std::fs::symlink_metadata(dir.join("sync.sqlite")) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return remove_sidecars(root, dir);
        }
        Err(error) => return Err(error.into()),
    };
    if main.is_file() && main.len() == 0 {
        remove_sidecars(root, dir)?;
    }
    Ok(())
}

fn remove_sidecars(root: &noko_fsafe::Root, dir: &Path) -> Result<()> {
    let mut removed = false;
    for name in SIDECARS {
        if dir.join(name).try_exists()? {
            root.remove_file(name)?;
            removed = true;
        }
    }
    if removed {
        root.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
    }
    Ok(())
}

impl Watermark {
    pub fn open(path: &Path) -> Result<Self> {
        let _guard = OPEN_GUARD
            .lock()
            .map_err(|_| crate::error::SearchError::Invalid("watermark open lock poisoned"))?;
        let mut attempt = 0;
        loop {
            let opened = Database::open(
                path,
                OpenMode::ReadWriteCreate,
                &options(),
                Default::default(),
            )
            .map_err(Into::into)
            .and_then(Self::from_database);
            match opened {
                Err(crate::error::SearchError::Sqlite(SqlitexError::SchemaChanged))
                    if attempt + 1 < SCHEMA_RETRIES =>
                {
                    attempt += 1;
                }
                other => return other,
            }
        }
    }
    pub fn in_memory() -> Result<Self> {
        let opts = SqliteOptions {
            enable_wal: false,
            multiprocess_wal: false,
            ..options()
        };
        Self::from_database(Database::open_in_memory(&opts, Default::default())?)
    }
    fn from_database(db: Database) -> Result<Self> {
        let conn = db.connection();
        // The facade selects `synchronous = NORMAL` for WAL databases; a cursor must
        // never be durable ahead of the index commit it describes, so keep FULL.
        conn.pragma_update(None, "synchronous", "FULL")?;
        let level: i64 = conn.pragma_query_value(None, "synchronous", |row| row.get(0))?;
        if level != 2 {
            return Err(crate::error::SearchError::Invalid(
                "sync.sqlite synchronous=FULL was not applied",
            ));
        }
        conn.execute_batch("CREATE TABLE IF NOT EXISTS sync_state(source TEXT PRIMARY KEY, applied_seq INTEGER NOT NULL, schema_version INTEGER NOT NULL)")?;
        for column in ["analyzer_identity", "source_instance"] {
            if has_column(conn, column)? {
                continue;
            }
            let sql =
                format!("ALTER TABLE sync_state ADD COLUMN {column} TEXT NOT NULL DEFAULT ''");
            // A concurrent opener may have added the column first.
            if let Err(error) = conn.execute(&sql, ())
                && !has_column(conn, column)?
            {
                return Err(error.into());
            }
        }
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS enrolled_memory_sources(source_id TEXT PRIMARY KEY);
             CREATE TABLE IF NOT EXISTS index_meta(id INTEGER PRIMARY KEY CHECK(id = 1), active_gen INTEGER NOT NULL, active_dir TEXT NOT NULL, enrollment_unverified INTEGER NOT NULL DEFAULT 0);
             INSERT OR IGNORE INTO enrolled_memory_sources(source_id)
             SELECT substr(source, 8, instr(substr(source, 8), ':') - 1)
             FROM sync_state WHERE source LIKE 'memory:%' AND instr(substr(source, 8), ':') > 1;",
        )?;
        Ok(Self { db })
    }

    /// Runs `f` in one transaction, committing on success.
    ///
    /// Turso fails statements inside an explicit transaction when another
    /// connection changed the schema, so the schema is probed right after
    /// `BEGIN`; a stale schema rolls back the empty transaction and retries
    /// (bounded). A schema change while `f` runs still fails closed.
    fn write<T>(&mut self, f: impl FnOnce(&Connection) -> Result<T>) -> Result<T> {
        let conn = self.db.connection_mut();
        let mut attempts = 0;
        loop {
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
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
                    conn.query_row("SELECT count(*) FROM sqlite_schema", (), |r| {
                        r.get::<_, i64>(0)
                    })?;
                }
                Err(error) => return Err(error.into()),
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn synchronous_level(&self) -> Result<i64> {
        Ok(self
            .db
            .connection()
            .pragma_query_value(None, "synchronous", |row| row.get(0))?)
    }

    fn conn(&self) -> &Connection {
        self.db.connection()
    }

    pub fn meta(&self) -> Result<Option<(u64, String, bool)>> {
        Ok(self
            .conn()
            .query_row(
                "SELECT active_gen, active_dir, enrollment_unverified FROM index_meta WHERE id = 1",
                (),
                |row| {
                    let unverified: i64 = row.get(2)?;
                    Ok((row.get(0)?, row.get(1)?, unverified != 0))
                },
            )
            .optional()?)
    }

    pub fn enrolled_sources(&self) -> Result<Vec<String>> {
        let mut statement = self
            .conn()
            .prepare("SELECT source_id FROM enrolled_memory_sources ORDER BY source_id")?;
        let sources = statement
            .query_map((), |row| row.get(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(sources)
    }

    pub fn all_states(&self) -> Result<Vec<SyncState>> {
        let mut statement = self.conn().prepare(
            "SELECT source, applied_seq, schema_version, analyzer_identity, source_instance FROM sync_state ORDER BY source",
        )?;
        let rows = statement
            .query_map((), |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn reset_for_recovery(
        &mut self,
        generation: u64,
        directory: &str,
        unverified: bool,
        version: u32,
        analyzer: &str,
    ) -> Result<()> {
        let generation = to_i64(generation, "generation overflow")?;
        self.write(|tx| {
            tx.execute("UPDATE sync_state SET applied_seq=0, schema_version=?1, analyzer_identity=?2, source_instance=''", params![version, analyzer])?;
            for source in ["tasks", "knowledge"] {
                tx.execute("INSERT OR IGNORE INTO sync_state(source, applied_seq, schema_version, analyzer_identity, source_instance) VALUES (?1, 0, ?2, ?3, '')", params![source, version, analyzer])?;
            }
            upsert_meta(tx, generation, directory, unverified)
        })
    }

    pub fn update_sync_state(
        &mut self,
        entries: &[(String, u64, String)],
        delete_sources: &[String],
        version: u32,
        analyzer: &str,
    ) -> Result<()> {
        self.write(|tx| {
            for source in delete_sources {
                tx.execute("DELETE FROM sync_state WHERE source=?1", params![source])?;
            }
            for (source, seq, instance) in entries {
                let seq = to_i64(*seq, "sequence overflow")?;
                // Monotonic per (instance, schema, analyzer): a changed identity resets
                // the cursor, otherwise it only moves forward.
                let advanced = tx.execute(
                    "UPDATE sync_state SET applied_seq=?2, schema_version=?3, analyzer_identity=?4, source_instance=?5 WHERE source=?1 AND (source_instance != ?5 OR schema_version != ?3 OR analyzer_identity != ?4 OR applied_seq < ?2)",
                    params![source, seq, version, analyzer, instance],
                )?;
                if advanced == 0 {
                    tx.execute(
                        "INSERT OR IGNORE INTO sync_state(source,applied_seq,schema_version,analyzer_identity,source_instance) VALUES (?1,?2,?3,?4,?5)",
                        params![source, seq, version, analyzer, instance],
                    )?;
                }
            }
            Ok(())
        })
    }

    pub fn enroll_memory_sources(&mut self, sources: &[String]) -> Result<()> {
        self.write(|tx| {
            for source in sources {
                tx.execute(
                    "INSERT OR IGNORE INTO enrolled_memory_sources(source_id) VALUES (?1)",
                    params![source],
                )?;
            }
            Ok(())
        })
    }

    pub fn publish_generation(
        &mut self,
        generation: u64,
        directory: &str,
        enrolled: &[String],
        entries: &[(String, u64, String)],
        settings: (u32, &str, bool),
    ) -> Result<()> {
        let (version, analyzer, unverified) = settings;
        let generation = to_i64(generation, "generation overflow")?;
        self.write(|tx| {
            tx.execute("DELETE FROM sync_state", ())?;
            tx.execute("DELETE FROM enrolled_memory_sources", ())?;
            for source in enrolled {
                tx.execute(
                    "INSERT INTO enrolled_memory_sources(source_id) VALUES (?1)",
                    params![source],
                )?;
            }
            for (source, seq, instance) in entries {
                tx.execute(
                    "INSERT INTO sync_state(source, applied_seq, schema_version, analyzer_identity, source_instance) VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![source, to_i64(*seq, "sequence overflow")?, version, analyzer, instance],
                )?;
            }
            upsert_meta(tx, generation, directory, unverified)
        })
    }
    pub fn set_enrollment_unverified(&self, value: bool) -> Result<()> {
        self.conn().execute(
            "UPDATE index_meta SET enrollment_unverified=?1 WHERE id=1",
            params![value],
        )?;
        Ok(())
    }
    pub fn get(&self, source: &str) -> Result<Option<(u64, u32, String)>> {
        Ok(self
            .conn()
            .query_row(
                "SELECT applied_seq,schema_version,analyzer_identity FROM sync_state WHERE source=?1",
                params![source],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?)
    }
    pub fn set_many(
        &mut self,
        entries: &[(&str, u64)],
        version: u32,
        analyzer: &str,
    ) -> Result<()> {
        self.write(|tx| {
            for (source, seq) in entries {
                let seq = to_i64(*seq, "sequence overflow")?;
                let advanced = tx.execute(
                    "UPDATE sync_state SET applied_seq=?2, schema_version=?3, analyzer_identity=?4 WHERE source=?1 AND (schema_version != ?3 OR analyzer_identity != ?4 OR applied_seq < ?2)",
                    params![source, seq, version, analyzer],
                )?;
                if advanced == 0 {
                    tx.execute(
                        "INSERT OR IGNORE INTO sync_state(source,applied_seq,schema_version,analyzer_identity) VALUES (?1,?2,?3,?4)",
                        params![source, seq, version, analyzer],
                    )?;
                }
            }
            Ok(())
        })
    }
}

fn has_column(conn: &Connection, column: &str) -> Result<bool> {
    let mut statement = conn.prepare("PRAGMA table_info(sync_state)")?;
    let names = statement
        .query_map((), |row| row.get::<_, String>(1))?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(names.iter().any(|name| name == column))
}

fn to_i64(value: u64, message: &'static str) -> Result<i64> {
    i64::try_from(value).map_err(|_| SearchError::Invalid(message))
}

/// Writes the single `index_meta` row (update first, insert when absent).
fn upsert_meta(tx: &Connection, generation: i64, directory: &str, unverified: bool) -> Result<()> {
    let updated = tx.execute(
        "UPDATE index_meta SET active_gen=?1, active_dir=?2, enrollment_unverified=?3 WHERE id=1",
        params![generation, directory, unverified],
    )?;
    if updated == 0 {
        tx.execute(
            "INSERT INTO index_meta(id, active_gen, active_dir, enrollment_unverified) VALUES (1, ?1, ?2, ?3)",
            params![generation, directory, unverified],
        )?;
    }
    Ok(())
}
