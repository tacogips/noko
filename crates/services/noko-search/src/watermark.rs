//! Durable sync cursors. They are advanced only after the index commit succeeds.
use crate::error::Result;
use rusqlite::{Connection, params};
use std::path::Path;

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
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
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
        Ok(Self { conn })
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
    pub fn reset(&self) -> Result<()> {
        self.conn.execute("DELETE FROM sync_state", [])?;
        Ok(())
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
