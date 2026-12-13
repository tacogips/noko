#![forbid(unsafe_code)]
//! Durable sync cursors. They are advanced only after the index commit succeeds.
use crate::error::Result;
use rusqlite::{Connection, params};
use std::path::Path;

type SyncState = (String, u64, u32, String, String);

pub(crate) struct Watermark {
    conn: Connection,
}
impl Watermark {
    pub fn open(path: &Path) -> Result<Self> {
        let conn = Connection::open_with_flags(
            path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE
                | rusqlite::OpenFlags::SQLITE_OPEN_CREATE
                | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        Self::from_connection(conn)
    }
    pub fn in_memory() -> Result<Self> {
        Self::from_connection(Connection::open_in_memory()?)
    }
    fn from_connection(conn: Connection) -> Result<Self> {
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.execute_batch("PRAGMA synchronous = FULL;")?;
        conn.execute_batch("CREATE TABLE IF NOT EXISTS sync_state(source TEXT PRIMARY KEY, applied_seq INTEGER NOT NULL, schema_version INTEGER NOT NULL)")?;
        let has_analyzer = conn
            .prepare("PRAGMA table_info(sync_state)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<std::result::Result<Vec<_>, _>>()?
            .iter()
            .any(|name| name == "analyzer_identity");
        if !has_analyzer
            && let Err(error) = conn.execute(
                "ALTER TABLE sync_state ADD COLUMN analyzer_identity TEXT NOT NULL DEFAULT ''",
                [],
            )
        {
            let exists = conn
                .prepare("PRAGMA table_info(sync_state)")?
                .query_map([], |row| row.get::<_, String>(1))?
                .collect::<std::result::Result<Vec<_>, _>>()?
                .iter()
                .any(|name| name == "analyzer_identity");
            if !exists {
                return Err(error.into());
            }
        }
        let has_source_instance = conn
            .prepare("PRAGMA table_info(sync_state)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<std::result::Result<Vec<_>, _>>()?
            .iter()
            .any(|name| name == "source_instance");
        if !has_source_instance
            && let Err(error) = conn.execute(
                "ALTER TABLE sync_state ADD COLUMN source_instance TEXT NOT NULL DEFAULT ''",
                [],
            )
        {
            let exists = conn
                .prepare("PRAGMA table_info(sync_state)")?
                .query_map([], |row| row.get::<_, String>(1))?
                .collect::<std::result::Result<Vec<_>, _>>()?
                .iter()
                .any(|name| name == "source_instance");
            if !exists {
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
        Ok(Self { conn })
    }
    pub fn meta(&self) -> Result<Option<(u64, String, bool)>> {
        use rusqlite::OptionalExtension;
        Ok(self
            .conn
            .query_row(
                "SELECT active_gen, active_dir, enrollment_unverified FROM index_meta WHERE id = 1",
                [],
                |row| {
                    let generation: i64 = row.get(0)?;
                    Ok((
                        u64::try_from(generation)
                            .map_err(|_| rusqlite::Error::IntegralValueOutOfRange(0, generation))?,
                        row.get(1)?,
                        row.get(2)?,
                    ))
                },
            )
            .optional()?)
    }

    pub fn enrolled_sources(&self) -> Result<Vec<String>> {
        let mut statement = self
            .conn
            .prepare("SELECT source_id FROM enrolled_memory_sources ORDER BY source_id")?;
        let sources = statement
            .query_map([], |row| row.get(0))?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(sources)
    }

    pub fn all_states(&self) -> Result<Vec<SyncState>> {
        let mut statement = self.conn.prepare(
            "SELECT source, applied_seq, schema_version, analyzer_identity, source_instance FROM sync_state ORDER BY source",
        )?;
        let rows = statement
            .query_map([], |row| {
                let seq: i64 = row.get(1)?;
                Ok((
                    row.get(0)?,
                    u64::try_from(seq)
                        .map_err(|_| rusqlite::Error::IntegralValueOutOfRange(1, seq))?,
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
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute("UPDATE sync_state SET applied_seq=0, schema_version=?1, analyzer_identity=?2, source_instance=''", params![version, analyzer])?;
        for source in ["tasks", "knowledge"] {
            tx.execute("INSERT INTO sync_state(source, applied_seq, schema_version, analyzer_identity, source_instance) VALUES (?1, 0, ?2, ?3, '') ON CONFLICT(source) DO NOTHING", params![source, version, analyzer])?;
        }
        tx.execute("INSERT INTO index_meta(id, active_gen, active_dir, enrollment_unverified) VALUES (1, ?1, ?2, ?3) ON CONFLICT(id) DO UPDATE SET active_gen=excluded.active_gen, active_dir=excluded.active_dir, enrollment_unverified=excluded.enrollment_unverified", params![i64::try_from(generation).map_err(|_| crate::error::SearchError::Invalid("generation overflow"))?, directory, unverified])?;
        tx.commit()?;
        Ok(())
    }

    pub fn update_sync_state(
        &mut self,
        entries: &[(String, u64, String)],
        delete_sources: &[String],
        version: u32,
        analyzer: &str,
    ) -> Result<()> {
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for source in delete_sources {
            tx.execute("DELETE FROM sync_state WHERE source=?1", [source])?;
        }
        for (source, seq, instance) in entries {
            let seq = i64::try_from(*seq)
                .map_err(|_| crate::error::SearchError::Invalid("sequence overflow"))?;
            tx.execute("INSERT INTO sync_state(source,applied_seq,schema_version,analyzer_identity,source_instance) VALUES (?1,?2,?3,?4,?5) ON CONFLICT(source) DO UPDATE SET applied_seq=excluded.applied_seq,schema_version=excluded.schema_version,analyzer_identity=excluded.analyzer_identity,source_instance=excluded.source_instance WHERE sync_state.source_instance != excluded.source_instance OR sync_state.schema_version != excluded.schema_version OR sync_state.analyzer_identity != excluded.analyzer_identity OR sync_state.applied_seq < excluded.applied_seq", params![source,seq,version,analyzer,instance])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn enroll_memory_sources(&mut self, sources: &[String]) -> Result<()> {
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for source in sources {
            tx.execute(
                "INSERT OR IGNORE INTO enrolled_memory_sources(source_id) VALUES (?1)",
                [source],
            )?;
        }
        tx.commit()?;
        Ok(())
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
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute("DELETE FROM sync_state", [])?;
        tx.execute("DELETE FROM enrolled_memory_sources", [])?;
        for source in enrolled {
            tx.execute(
                "INSERT INTO enrolled_memory_sources(source_id) VALUES (?1)",
                [source],
            )?;
        }
        for (source, seq, instance) in entries {
            tx.execute(
                "INSERT INTO sync_state(source, applied_seq, schema_version, analyzer_identity, source_instance) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![source, i64::try_from(*seq).map_err(|_| crate::error::SearchError::Invalid("sequence overflow"))?, version, analyzer, instance],
            )?;
        }
        tx.execute(
            "INSERT INTO index_meta(id, active_gen, active_dir, enrollment_unverified) VALUES (1, ?1, ?2, ?3) ON CONFLICT(id) DO UPDATE SET active_gen=excluded.active_gen, active_dir=excluded.active_dir, enrollment_unverified=excluded.enrollment_unverified",
            params![i64::try_from(generation).map_err(|_| crate::error::SearchError::Invalid("generation overflow"))?, directory, unverified],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub fn set_enrollment_unverified(&self, value: bool) -> Result<()> {
        self.conn.execute(
            "UPDATE index_meta SET enrollment_unverified=?1 WHERE id=1",
            [value],
        )?;
        Ok(())
    }
    pub fn get(&self, source: &str) -> Result<Option<(u64, u32, String)>> {
        use rusqlite::OptionalExtension;
        Ok(self
            .conn
            .query_row(
                "SELECT applied_seq,schema_version,analyzer_identity FROM sync_state WHERE source=?1",
                [source],
                |r| {
                    Ok((
                        u64::try_from(r.get::<_, i64>(0)?)
                            .map_err(|_| rusqlite::Error::IntegralValueOutOfRange(0, -1))?,
                        r.get(1)?,
                        r.get(2)?,
                    ))
                },
            )
            .optional()?)
    }
    pub fn set_many(
        &mut self,
        entries: &[(&str, u64)],
        version: u32,
        analyzer: &str,
    ) -> Result<()> {
        let tx = self
            .conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for (source, seq) in entries {
            tx.execute("INSERT INTO sync_state(source,applied_seq,schema_version,analyzer_identity) VALUES(?1,?2,?3,?4) ON CONFLICT(source) DO UPDATE SET applied_seq=excluded.applied_seq,schema_version=excluded.schema_version,analyzer_identity=excluded.analyzer_identity WHERE sync_state.schema_version != excluded.schema_version OR sync_state.analyzer_identity != excluded.analyzer_identity OR sync_state.applied_seq < excluded.applied_seq", params![source,i64::try_from(*seq).map_err(|_| crate::error::SearchError::Invalid("sequence overflow"))?,version,analyzer])?;
        }
        tx.commit()?;
        Ok(())
    }
}
