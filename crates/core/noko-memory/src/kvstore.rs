//! Transactional JSON key-value storage.
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use serde_json::Value;
use std::{
    path::{Path, PathBuf},
    time::Duration,
};

/// Key-value storage failure.
#[derive(Debug, thiserror::Error)]
pub enum KvError {
    #[error("invalid store identifier")]
    InvalidStoreId,
    #[error("scope or key exceeds its byte limit")]
    KeyTooLong,
    #[error("unsupported store schema")]
    UnsupportedSchema,
    #[error("database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("invalid stored JSON: {0}")]
    Json(#[from] serde_json::Error),
}

/// One JSON entry returned by a prefix scan.
#[derive(Clone, Debug, PartialEq)]
pub struct KvEntry {
    pub key: String,
    pub value: Value,
}

/// A SQLite-backed store, scoped to a validated file name.
pub struct KvStore {
    path: PathBuf,
}
impl KvStore {
    /// Construct a store rooted at an existing directory.
    pub fn new(root: &Path, store_id: &str) -> Result<Self, KvError> {
        if store_id.is_empty()
            || store_id == "."
            || store_id.contains("..")
            || !store_id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        {
            return Err(KvError::InvalidStoreId);
        }
        Ok(Self {
            path: root.join(format!("{store_id}.sqlite")),
        })
    }
    fn open(&self) -> Result<Connection, KvError> {
        let conn = Connection::open_with_flags(
            &self.path,
            OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_CREATE
                | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        conn.busy_timeout(Duration::from_millis(5_000))?;
        let version: i64 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
        if version != 0 {
            return Err(KvError::UnsupportedSchema);
        }
        conn.pragma_update(None, "journal_mode", "DELETE")?;
        conn.execute_batch("CREATE TABLE IF NOT EXISTS kv_entries (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope, key));")?;
        Ok(conn)
    }
    fn validate(scope: &str, key: &str) -> Result<(), KvError> {
        if scope.len() > 512 || key.len() > 1024 {
            Err(KvError::KeyTooLong)
        } else {
            Ok(())
        }
    }
    /// Read one value; a present JSON null is distinct from a missing row.
    pub fn get(&self, scope: &str, key: &str) -> Result<Option<Value>, KvError> {
        Self::validate(scope, key)?;
        let conn = self.open()?;
        let data: Option<String> = conn
            .query_row(
                "SELECT value FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
                |r| r.get(0),
            )
            .optional()?;
        data.map(|v| serde_json::from_str(&v).map_err(KvError::from))
            .transpose()
    }
    /// Read all keys with the given literal prefix, in key order.
    pub fn scan_prefix(&self, scope: &str, prefix: &str) -> Result<Vec<KvEntry>, KvError> {
        Self::validate(scope, prefix)?;
        let conn = self.open()?;
        let mut statement = conn
            .prepare("SELECT key, value FROM kv_entries WHERE scope=?1 AND key>=?2 ORDER BY key")?;
        let mut rows = statement.query(params![scope, prefix])?;
        let mut result = Vec::new();
        while let Some(row) = rows.next()? {
            let key: String = row.get(0)?;
            if !key.starts_with(prefix) {
                break;
            }
            let value: String = row.get(1)?;
            result.push(KvEntry {
                key,
                value: serde_json::from_str(&value)?,
            });
        }
        Ok(result)
    }
    /// Atomically replace or delete a value if the existing value matches.
    pub fn compare_exchange(
        &self,
        scope: &str,
        key: &str,
        expected: Option<&Value>,
        next: Option<&Value>,
    ) -> Result<bool, KvError> {
        Self::validate(scope, key)?;
        let mut conn = self.open()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let data: Option<String> = tx
            .query_row(
                "SELECT value FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
                |r| r.get(0),
            )
            .optional()?;
        let current: Option<Value> = data.map(|v| serde_json::from_str(&v)).transpose()?;
        if current.as_ref() != expected {
            return Ok(false);
        }
        if let Some(value) = next {
            tx.execute("INSERT INTO kv_entries(scope,key,value) VALUES(?1,?2,?3) ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value", params![scope,key,serde_json::to_string(value)?])?;
        } else {
            tx.execute(
                "DELETE FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
            )?;
        }
        tx.commit()?;
        Ok(true)
    }
}
