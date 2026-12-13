//! Transactional JSON key-value storage.
use crate::sql::Db;
use noko_sqlitex::turso::{OptionalExtension, TransactionBehavior, params};
use serde_json::Value;
use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// Key-value storage failure.
#[derive(Debug, thiserror::Error)]
pub enum KvError {
    #[error("invalid store identifier")]
    InvalidStoreId,
    #[error("scope or key exceeds its byte limit")]
    KeyTooLong,
    #[error("invalid list bounds")]
    InvalidListBounds,
    #[error("stored values exceed byte limit")]
    ValueTooLarge,
    #[error("unsupported store schema")]
    UnsupportedSchema,
    #[error("operation cancelled")]
    Cancelled,
    #[error("database error: {0}")]
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
    #[error("invalid stored JSON: {0}")]
    Json(#[from] serde_json::Error),
}

impl From<crate::sql::OpenError> for KvError {
    fn from(error: crate::sql::OpenError) -> Self {
        match error {
            crate::sql::OpenError::UnsupportedVersion(_) => Self::UnsupportedSchema,
            crate::sql::OpenError::Sqlite(error) => Self::Sqlite(error),
        }
    }
}

/// One JSON entry returned by a prefix scan.
#[derive(Clone, Debug, PartialEq)]
pub struct KvEntry {
    pub key: String,
    pub value: Value,
}

/// A stored value and its creation and last update timestamps.
#[derive(Clone, Debug, PartialEq)]
pub struct KvRecord {
    pub key: String,
    pub value: Value,
    pub created_at: String,
    pub updated_at: String,
}

/// A SQLite-backed store, scoped to a validated file name.
#[derive(Clone)]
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
    fn open(&self) -> Result<Db, KvError> {
        self.open_with_timeout(Duration::from_millis(5_000))
    }
    fn open_with_timeout(&self, timeout: Duration) -> Result<Db, KvError> {
        // A concurrent creator may publish the table while this connection waits
        // for the write lock; Turso then fails the transaction closed, so retry.
        let mut attempts = 0;
        loop {
            match self.open_once(timeout) {
                Err(KvError::Sqlite(error)) if error.is_schema_changed() && attempts < 3 => {
                    attempts += 1;
                }
                result => return result,
            }
        }
    }
    fn open_once(&self, timeout: Duration) -> Result<Db, KvError> {
        // Greenfield WAL mode: the facade enables multi-process WAL on open.
        let _first_use = crate::sql::first_use_guard(&self.path);
        let mut conn = crate::sql::open_writable(
            &self.path,
            true,
            timeout,
            crate::sql::SupportedVersions {
                min: 0,
                max: 0,
                empty_zero: false,
            },
        )?;
        let version: i64 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
        if version != 0 {
            return Err(KvError::UnsupportedSchema);
        }
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS kv_entries (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, created_at TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL DEFAULT '', PRIMARY KEY(scope, key));")?;
        let columns = {
            let mut statement = tx.prepare("PRAGMA table_info(kv_entries)")?;
            let columns = statement.query_map((), |row| row.get::<_, String>(1))?;
            columns.collect::<Result<Vec<_>, _>>()?
        };
        for column in ["created_at", "updated_at"] {
            if !columns.iter().any(|name| name == column) {
                tx.execute_batch(&format!(
                    "ALTER TABLE kv_entries ADD COLUMN {column} TEXT NOT NULL DEFAULT ''"
                ))?;
            }
        }
        tx.commit()?;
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
    /// Retrieve an entry including timestamps. Legacy records have empty timestamps.
    pub fn get_entry(&self, scope: &str, key: &str) -> Result<Option<KvRecord>, KvError> {
        Self::validate(scope, key)?;
        let conn = self.open()?;
        let row: Option<(String, String, String)> = conn
            .query_row(
                "SELECT value, created_at, updated_at FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        row.map(|(value, created_at, updated_at)| {
            Ok(KvRecord {
                key: key.to_owned(),
                value: serde_json::from_str(&value)?,
                created_at,
                updated_at,
            })
        })
        .transpose()
    }

    /// Retrieve an entry only if its stored key, JSON and timestamps fit the byte limit.
    pub fn get_entry_bounded(
        &self,
        scope: &str,
        key: &str,
        max_bytes: usize,
    ) -> Result<Option<KvRecord>, KvError> {
        Self::validate(scope, key)?;
        let conn = self.open()?;
        let limit = i64::try_from(max_bytes).unwrap_or(i64::MAX);
        let row: Option<(Option<String>, Option<String>, Option<String>)> = conn.query_row(
            "SELECT CASE WHEN octet_length(key)+octet_length(value)+octet_length(created_at)+octet_length(updated_at) <= ?3 THEN value END, CASE WHEN octet_length(key)+octet_length(value)+octet_length(created_at)+octet_length(updated_at) <= ?3 THEN created_at END, CASE WHEN octet_length(key)+octet_length(value)+octet_length(created_at)+octet_length(updated_at) <= ?3 THEN updated_at END FROM kv_entries WHERE scope=?1 AND key=?2",
            params![scope, key, limit], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        ).optional()?;
        row.map(|(value, created_at, updated_at)| {
            Ok(KvRecord {
                key: key.to_owned(),
                value: serde_json::from_str(&value.ok_or(KvError::ValueTooLarge)?)?,
                created_at: created_at.ok_or(KvError::ValueTooLarge)?,
                updated_at: updated_at.ok_or(KvError::ValueTooLarge)?,
            })
        })
        .transpose()
    }

    /// Set a value atomically, preserving its original creation timestamp.
    pub fn set(
        &self,
        scope: &str,
        key: &str,
        value: &Value,
        timestamp: &str,
    ) -> Result<KvRecord, KvError> {
        Self::validate(scope, key)?;
        let mut conn = self.open()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute("INSERT INTO kv_entries(scope,key,value,created_at,updated_at) VALUES(?1,?2,?3,?4,?4) ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at", params![scope, key, serde_json::to_string(value)?, timestamp])?;
        let created_at = tx.query_row(
            "SELECT created_at FROM kv_entries WHERE scope=?1 AND key=?2",
            params![scope, key],
            |row| row.get(0),
        )?;
        tx.commit()?;
        Ok(KvRecord {
            key: key.to_owned(),
            value: value.clone(),
            created_at,
            updated_at: timestamp.to_owned(),
        })
    }

    /// Set a value only if the resulting stored record fits the byte limit.
    pub fn set_bounded(
        &self,
        scope: &str,
        key: &str,
        value: &Value,
        timestamp: &str,
        max_bytes: usize,
    ) -> Result<KvRecord, KvError> {
        self.set_bounded_inner(scope, key, value, timestamp, max_bytes, None)
    }

    /// Set a value atomically, aborting before commit when cancellation is observed.
    pub fn set_bounded_cancellable(
        &self,
        scope: &str,
        key: &str,
        value: &Value,
        timestamp: &str,
        max_bytes: usize,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<KvRecord, KvError> {
        self.retry_cancellable(cancel, || {
            self.set_bounded_inner(scope, key, value, timestamp, max_bytes, Some(cancel))
        })
    }

    fn set_bounded_inner(
        &self,
        scope: &str,
        key: &str,
        value: &Value,
        timestamp: &str,
        max_bytes: usize,
        cancel: Option<&tokio_util::sync::CancellationToken>,
    ) -> Result<KvRecord, KvError> {
        Self::validate(scope, key)?;
        let encoded = serde_json::to_string(value)?;
        let mut conn = if cancel.is_some() {
            self.open_with_timeout(Duration::ZERO)?
        } else {
            self.open()?
        };
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let existing: Option<i64> = tx
            .query_row(
                "SELECT length(CAST(created_at AS BLOB)) FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
                |row| row.get(0),
            )
            .optional()?;
        let created_len = match existing {
            Some(bytes) => usize::try_from(bytes).map_err(|_| KvError::ValueTooLarge)?,
            None => timestamp.len(),
        };
        let fits = [key.len(), encoded.len(), created_len, timestamp.len()]
            .into_iter()
            .try_fold(max_bytes, |remaining, size| remaining.checked_sub(size));
        if fits.is_none() {
            return Err(KvError::ValueTooLarge);
        }
        tx.execute("INSERT INTO kv_entries(scope,key,value,created_at,updated_at) VALUES(?1,?2,?3,?4,?4) ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at", params![scope, key, encoded, timestamp])?;
        let created_at = tx.query_row(
            "SELECT created_at FROM kv_entries WHERE scope=?1 AND key=?2",
            params![scope, key],
            |row| row.get(0),
        )?;
        if cancel.is_some_and(tokio_util::sync::CancellationToken::is_cancelled) {
            return Err(KvError::Cancelled);
        }
        tx.commit()?;
        Ok(KvRecord {
            key: key.to_owned(),
            value: value.clone(),
            created_at,
            updated_at: timestamp.to_owned(),
        })
    }

    fn retry_cancellable<T>(
        &self,
        cancel: &tokio_util::sync::CancellationToken,
        mut operation: impl FnMut() -> Result<T, KvError>,
    ) -> Result<T, KvError> {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if cancel.is_cancelled() {
                return Err(KvError::Cancelled);
            }
            match operation() {
                Err(KvError::Sqlite(error)) if error.is_busy() && Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                result => return result,
            }
        }
    }

    /// Delete one entry and return whether it existed.
    pub fn delete(&self, scope: &str, key: &str) -> Result<bool, KvError> {
        Self::validate(scope, key)?;
        Ok(self.open()?.execute(
            "DELETE FROM kv_entries WHERE scope=?1 AND key=?2",
            params![scope, key],
        )? > 0)
    }

    /// Delete atomically, aborting before commit when cancellation is observed.
    pub fn delete_cancellable(
        &self,
        scope: &str,
        key: &str,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<bool, KvError> {
        Self::validate(scope, key)?;
        self.retry_cancellable(cancel, || {
            let mut conn = self.open_with_timeout(Duration::ZERO)?;
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let deleted = tx.execute(
                "DELETE FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
            )? > 0;
            if cancel.is_cancelled() {
                return Err(KvError::Cancelled);
            }
            tx.commit()?;
            Ok(deleted)
        })
    }

    /// List literal-prefix matches in key order with bounded pagination.
    pub fn list(
        &self,
        scope: &str,
        prefix: &str,
        limit: usize,
        offset: usize,
    ) -> Result<Vec<KvRecord>, KvError> {
        Self::validate(scope, prefix)?;
        if !(1..=1000).contains(&limit) || offset > 100_000 {
            return Err(KvError::InvalidListBounds);
        }
        let conn = self.open()?;
        let mut statement = conn.prepare("SELECT key,value,created_at,updated_at FROM kv_entries WHERE scope=?1 AND substr(CAST(key AS BLOB),1,length(CAST(?2 AS BLOB)))=CAST(?2 AS BLOB) ORDER BY key LIMIT ?3 OFFSET ?4")?;
        let mut rows = statement.query(params![scope, prefix, limit as i64, offset as i64])?;
        let mut result = Vec::new();
        while let Some(row) = rows.next()? {
            let value: String = row.get(1)?;
            result.push(KvRecord {
                key: row.get(0)?,
                value: serde_json::from_str(&value)?,
                created_at: row.get(2)?,
                updated_at: row.get(3)?,
            });
        }
        Ok(result)
    }

    /// List records while limiting combined key, JSON and timestamp bytes read.
    pub fn list_bounded(
        &self,
        scope: &str,
        prefix: &str,
        limit: usize,
        offset: usize,
        max_bytes: usize,
    ) -> Result<Vec<KvRecord>, KvError> {
        Self::validate(scope, prefix)?;
        if !(1..=1000).contains(&limit) || offset > 100_000 {
            return Err(KvError::InvalidListBounds);
        }
        let mut conn = self.open()?;
        let tx = conn.transaction()?;
        let mut statement = tx.prepare("SELECT CASE WHEN length(CAST(key AS BLOB)) <= ?5 THEN key END,length(CAST(key AS BLOB)),length(CAST(value AS BLOB)),length(CAST(created_at AS BLOB)),length(CAST(updated_at AS BLOB)) FROM kv_entries WHERE scope=?1 AND substr(CAST(key AS BLOB),1,length(CAST(?2 AS BLOB)))=CAST(?2 AS BLOB) ORDER BY key LIMIT ?3 OFFSET ?4")?;
        let max = i64::try_from(max_bytes).unwrap_or(i64::MAX);
        let mut rows = statement.query(params![scope, prefix, limit as i64, offset as i64, max])?;
        let mut remaining = max_bytes;
        let mut result = Vec::new();
        while let Some(row) = rows.next()? {
            let key: String = row
                .get::<_, Option<String>>(0)?
                .ok_or(KvError::ValueTooLarge)?;
            for index in 1..=4 {
                let bytes = usize::try_from(row.get::<_, i64>(index)?)
                    .map_err(|_| KvError::ValueTooLarge)?;
                remaining = remaining.checked_sub(bytes).ok_or(KvError::ValueTooLarge)?;
            }
            let (value, created_at, updated_at): (String, String, String) = tx.query_row(
                "SELECT value,created_at,updated_at FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )?;
            result.push(KvRecord {
                key,
                value: serde_json::from_str(&value)?,
                created_at,
                updated_at,
            });
        }
        Ok(result)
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
        self.compare_exchange_bounded(scope, key, expected, next, usize::MAX)
    }

    /// Compare and exchange without materializing a stored JSON value over the byte limit.
    pub fn compare_exchange_bounded(
        &self,
        scope: &str,
        key: &str,
        expected: Option<&Value>,
        next: Option<&Value>,
        max_value_bytes: usize,
    ) -> Result<bool, KvError> {
        Self::validate(scope, key)?;
        let mut conn = self.open()?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let limit = i64::try_from(max_value_bytes).unwrap_or(i64::MAX);
        let data: Option<Option<String>> = tx
            .query_row(
                "SELECT CASE WHEN octet_length(value)<=?3 THEN value END FROM kv_entries WHERE scope=?1 AND key=?2",
                params![scope, key, limit],
                |r| r.get(0),
            )
            .optional()?;
        let current: Option<Value> = data
            .map(|v| Ok::<_, KvError>(serde_json::from_str(&v.ok_or(KvError::ValueTooLarge)?)?))
            .transpose()?;
        if current.as_ref() != expected {
            return Ok(false);
        }
        if let Some(value) = next {
            let encoded = serde_json::to_string(value)?;
            if encoded.len() > max_value_bytes {
                return Err(KvError::ValueTooLarge);
            }
            tx.execute("INSERT INTO kv_entries(scope,key,value,created_at,updated_at) VALUES(?1,?2,?3,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now')) ON CONFLICT(scope,key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at", params![scope,key,encoded])?;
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
