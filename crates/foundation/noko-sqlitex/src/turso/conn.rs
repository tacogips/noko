//! Synchronous Turso connections and transactions.
use super::cancel::{CancelWatcher, check_cancel};
use super::{Params, Row, SqlitexError, Statement, ToSql};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[cfg(test)]
thread_local! {
    static PREPARE_SCHEMA_FAILURES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// A synchronous connection to a Turso database.
pub struct Connection {
    pub(crate) inner: Arc<::turso::core::Connection>,
    pub(crate) cancel: CancellationToken,
    pub(crate) watcher: CancelWatcher,
}

impl Connection {
    pub(crate) fn new(inner: Arc<::turso::core::Connection>, cancel: CancellationToken) -> Self {
        let watcher = CancelWatcher::install(Arc::clone(&inner), &cancel);
        Self {
            inner,
            cancel,
            watcher,
        }
    }

    /// Prepares one SQL statement.
    pub fn prepare(&self, sql: &str) -> Result<Statement<'_>, SqlitexError> {
        check_cancel(&self.cancel)?;
        for attempt in 0..4 {
            #[cfg(test)]
            let prepared = if PREPARE_SCHEMA_FAILURES.with(|count| {
                let n = count.get();
                if n > 0 {
                    count.set(n - 1);
                    true
                } else {
                    false
                }
            }) {
                Err(::turso::core::LimboError::SchemaUpdated)
            } else {
                self.inner.prepare(sql)
            };
            #[cfg(not(test))]
            let prepared = self.inner.prepare(sql);
            match prepared {
                Ok(stmt) => {
                    return Ok(Statement::new(
                        stmt,
                        Arc::clone(&self.inner),
                        self.cancel.clone(),
                    ));
                }
                Err(::turso::core::LimboError::SchemaUpdated)
                    if attempt < 3 && self.inner.get_auto_commit() =>
                {
                    self.inner.maybe_reparse_schema()?
                }
                Err(error) => return Err(map_cancelled_driver(error, &self.cancel)),
            }
        }
        unreachable!("bounded schema retry")
    }
    /// Prepares a statement; no cross-call statement cache is retained.
    pub fn prepare_cached(&self, sql: &str) -> Result<Statement<'_>, SqlitexError> {
        self.prepare(sql)
    }
    pub fn execute<P: Params>(&self, sql: &str, params: P) -> Result<usize, SqlitexError> {
        self.prepare(sql)?.execute(params)
    }
    pub fn query_row<P: Params, T, F>(&self, sql: &str, params: P, f: F) -> Result<T, SqlitexError>
    where
        F: FnOnce(&Row<'_>) -> Result<T, SqlitexError>,
    {
        self.prepare(sql)?.query_row(params, f)
    }
    /// Executes a batch one prepared statement at a time, preserving Interrupt errors.
    pub fn execute_batch(&self, sql: &str) -> Result<(), SqlitexError> {
        let mut remaining = sql;
        while !remaining.trim().is_empty() {
            check_cancel(&self.cancel)?;
            let mut statement = self.prepare(remaining)?;
            let offset = statement.tail_offset();
            {
                let mut rows = statement.query(())?;
                while rows.next()?.is_some() {}
            }
            if offset == 0 || offset > remaining.len() || !remaining.is_char_boundary(offset) {
                return Err(SqlitexError::InvalidQuery(
                    "invalid statement boundary".into(),
                ));
            }
            remaining = &remaining[offset..];
        }
        Ok(())
    }
    pub fn is_autocommit(&self) -> bool {
        self.inner.get_auto_commit()
    }
    pub fn is_interrupted(&self) -> bool {
        self.cancel.is_cancelled() || self.inner.is_interrupted()
    }
    pub fn changes(&self) -> u64 {
        u64::try_from(self.inner.changes()).unwrap_or(0)
    }
    pub fn last_insert_rowid(&self) -> i64 {
        self.inner.last_insert_rowid()
    }
    pub fn pragma_query_value<T, F>(
        &self,
        schema: Option<&str>,
        name: &str,
        f: F,
    ) -> Result<T, SqlitexError>
    where
        F: FnOnce(&Row<'_>) -> Result<T, SqlitexError>,
    {
        let pragma = pragma_name(schema, name)?;
        self.query_row(&format!("PRAGMA {pragma}"), (), f)
    }
    pub fn pragma_update<T: ToSql>(
        &self,
        schema: Option<&str>,
        name: &str,
        value: T,
    ) -> Result<(), SqlitexError> {
        let pragma = pragma_name(schema, name)?;
        let literal = match value.to_sql()? {
            super::SqlValue::Null => "NULL".into(),
            super::SqlValue::Int(v) => v.to_string(),
            super::SqlValue::Real(v) if v.is_finite() => v.to_string(),
            super::SqlValue::Text(v) => format!("'{}'", v.replace('\'', "''")),
            _ => {
                return Err(SqlitexError::InvalidQuery(
                    "unsupported pragma value".into(),
                ));
            }
        };
        self.execute_batch(&format!("PRAGMA {pragma} = {literal}"))
    }
    pub fn transaction(&mut self) -> Result<Txn<'_>, SqlitexError> {
        self.transaction_with_behavior(TransactionBehavior::Deferred)
    }
    pub fn transaction_with_behavior(
        &mut self,
        behavior: TransactionBehavior,
    ) -> Result<Txn<'_>, SqlitexError> {
        let sql = match behavior {
            TransactionBehavior::Deferred => "BEGIN DEFERRED",
            TransactionBehavior::Immediate => "BEGIN IMMEDIATE",
            TransactionBehavior::Exclusive => "BEGIN EXCLUSIVE",
        };
        self.execute_batch(sql)?;
        Ok(Txn {
            connection: self,
            finished: false,
        })
    }
}

pub(crate) fn map_cancelled_driver(
    error: ::turso::core::LimboError,
    cancel: &CancellationToken,
) -> SqlitexError {
    if cancel.is_cancelled()
        && matches!(
            error,
            ::turso::core::LimboError::Busy | ::turso::core::LimboError::BusySnapshot
        )
    {
        SqlitexError::Cancelled
    } else {
        error.into()
    }
}

fn pragma_name(schema: Option<&str>, name: &str) -> Result<String, SqlitexError> {
    fn valid(s: &str) -> bool {
        !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
    }
    if !valid(name) || schema.is_some_and(|s| !valid(s)) {
        return Err(SqlitexError::InvalidQuery(
            "invalid pragma identifier".into(),
        ));
    }
    Ok(schema.map_or_else(|| name.to_owned(), |s| format!("{s}.{name}")))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransactionBehavior {
    Deferred,
    Immediate,
    Exclusive,
}

/// A transaction that rolls back on drop unless committed.
pub struct Txn<'conn> {
    connection: &'conn Connection,
    finished: bool,
}
impl Txn<'_> {
    pub fn connection(&self) -> &Connection {
        self.connection
    }
    pub fn execute<P: Params>(&self, sql: &str, params: P) -> Result<usize, SqlitexError> {
        self.connection.execute(sql, params)
    }
    pub fn execute_batch(&self, sql: &str) -> Result<(), SqlitexError> {
        self.connection.execute_batch(sql)
    }
    pub fn query_row<P: Params, T, F>(&self, sql: &str, params: P, f: F) -> Result<T, SqlitexError>
    where
        F: FnOnce(&Row<'_>) -> Result<T, SqlitexError>,
    {
        self.connection.query_row(sql, params, f)
    }
    pub fn prepare(&self, sql: &str) -> Result<Statement<'_>, SqlitexError> {
        self.connection.prepare(sql)
    }
    pub fn prepare_cached(&self, sql: &str) -> Result<Statement<'_>, SqlitexError> {
        self.connection.prepare_cached(sql)
    }
    pub fn commit(mut self) -> Result<(), SqlitexError> {
        check_cancel(&self.connection.cancel)?;
        let _guard = self.connection.watcher.hold();
        let mut statement = self.connection.inner.prepare("COMMIT")?;
        statement.run_with_row_callback(|_| Ok(()))?;
        self.finished = true;
        Ok(())
    }
}
impl Drop for Txn<'_> {
    fn drop(&mut self) {
        if !self.finished {
            let _guard = self.connection.watcher.hold();
            if let Ok(mut statement) = self.connection.inner.prepare("ROLLBACK") {
                let _ = statement.run_with_row_callback(|_| Ok(()));
            }
        }
    }
}

/// Owns a database and its synchronous connection.
pub struct Database {
    conn: Connection,
    _database: Arc<::turso::core::Database>,
}

impl Database {
    pub fn open(
        path: &std::path::Path,
        mode: super::OpenMode,
        opts: &super::SqliteOptions,
        cancel: CancellationToken,
    ) -> Result<Self, SqlitexError> {
        use super::OpenMode;
        use super::snapshot::{Captured, read_gated};
        check_cancel(&cancel)?;
        if opts.enable_vacuum && opts.multiprocess_wal {
            return Err(SqlitexError::InvalidOptions(
                "vacuum and multiprocess WAL cannot be combined".into(),
            ));
        }
        let writable = matches!(
            mode,
            OpenMode::ReadWriteCreate | OpenMode::ReadWriteExisting
        );
        if !writable {
            // The inode gate is held for the whole capture (or while attaching to a
            // live in-process database), so a concurrent same-process writable open
            // cannot lock the inode before capture descriptors close.
            let (captured, guard) = read_gated(path, opts, &cancel)?;
            let (database, inner) = match captured {
                Captured::Snapshot(snapshot) => {
                    drop(guard);
                    snapshot.open_readonly()?
                }
                Captured::Live(live) => {
                    let inner = live.connect()?;
                    {
                        let mut pragma = inner.prepare("PRAGMA query_only = 1")?;
                        pragma.run_with_row_callback(|_| Ok(()))?;
                    }
                    if !inner.get_query_only() {
                        return Err(SqlitexError::Driver("query_only was not applied".into()));
                    }
                    drop(guard);
                    (live, inner)
                }
            };
            return Self::finish_open(database, inner, opts, cancel, false);
        }
        let db = super::open::open_writable(path, mode, opts, &cancel)?;
        let inner = db.connect()?;
        Self::finish_open(db, inner, opts, cancel, true)
    }

    /// Opens a writable database using a caller-provided, prevalidated IO adapter.
    pub fn open_with_io(
        io: Arc<dyn ::turso::core::IO>,
        path: &str,
        mode: super::OpenMode,
        opts: &super::SqliteOptions,
        cancel: CancellationToken,
    ) -> Result<Self, SqlitexError> {
        check_cancel(&cancel)?;
        if opts.enable_vacuum && opts.multiprocess_wal {
            return Err(SqlitexError::InvalidOptions(
                "vacuum and multiprocess WAL cannot be combined".into(),
            ));
        }
        if opts.max_supported_version.is_some() {
            return Err(SqlitexError::InvalidOptions(
                "custom IO does not support schema-version preflight".into(),
            ));
        }
        let flags = match mode {
            super::OpenMode::ReadWriteCreate => ::turso::core::OpenFlags::Create,
            super::OpenMode::ReadWriteExisting => ::turso::core::OpenFlags::empty(),
            _ => {
                return Err(SqlitexError::InvalidOptions(
                    "custom IO only supports writable opens".into(),
                ));
            }
        };
        let dbopts = ::turso::core::DatabaseOpts::new()
            .with_multiprocess_wal(opts.multiprocess_wal)
            .with_vacuum(opts.enable_vacuum)
            .with_attach(opts.enable_attach);
        let is_memory = path.starts_with(":memory:") || path.starts_with("file::memory:");
        let mut guard = if is_memory {
            None
        } else {
            io.file_id(path).ok().map(super::gate::lock_inode)
        };
        let database = ::turso::core::Database::open_file_with_flags(
            Arc::clone(&io),
            path,
            flags,
            dbopts,
            None,
            Arc::new(::turso::core::SqliteDialect),
        )?;
        if !is_memory && let Ok(id) = io.file_id(path) {
            if guard.as_ref().is_none_or(|held| held.id() != id) {
                drop(guard.take());
                guard = Some(super::gate::lock_inode(id));
            }
            if super::gate::record_identity(&database, id).is_err() {
                return Err(SqlitexError::FileReplaced(path.into()));
            }
        }
        drop(guard);
        let connection = database.connect()?;
        Self::finish_open(database, connection, opts, cancel, true)
    }

    pub fn open_memory_readonly_snapshot(
        main_bytes: Vec<u8>,
        wal_bytes: Option<Vec<u8>>,
        opts: &super::SqliteOptions,
        cancel: CancellationToken,
    ) -> Result<Self, SqlitexError> {
        check_cancel(&cancel)?;
        let io = super::ReadOnlyMemorySnapshotIo::from_bytes(main_bytes, wal_bytes)?;
        let (db, conn) = io.open_isolated()?;
        Self::finish_open(db, conn, opts, cancel, false)
    }

    pub fn open_in_memory(
        opts: &super::SqliteOptions,
        cancel: CancellationToken,
    ) -> Result<Self, SqlitexError> {
        check_cancel(&cancel)?;
        if opts.enable_vacuum && opts.multiprocess_wal {
            return Err(SqlitexError::InvalidOptions(
                "vacuum and multiprocess WAL cannot be combined".into(),
            ));
        }
        let io = Arc::new(::turso::core::MemoryIO::new());
        let db = ::turso::core::Database::open_file_with_flags(
            io,
            ":memory:",
            ::turso::core::OpenFlags::Create,
            ::turso::core::DatabaseOpts::new()
                .with_vacuum(opts.enable_vacuum)
                .with_attach(opts.enable_attach),
            None,
            Arc::new(::turso::core::SqliteDialect),
        )?;
        let conn = db.connect()?;
        Self::finish_open(db, conn, opts, cancel, true)
    }

    fn finish_open(
        db: Arc<::turso::core::Database>,
        inner: Arc<::turso::core::Connection>,
        opts: &super::SqliteOptions,
        cancel: CancellationToken,
        writable: bool,
    ) -> Result<Self, SqlitexError> {
        let wait = opts.wait_for_locks;
        let timeout = opts.busy_timeout;
        let token = cancel.clone();
        let started = std::sync::Mutex::new(std::time::Instant::now());
        inner.set_busy_handler(Some(Box::new(move |count| {
            if !wait || token.is_cancelled() {
                return 0;
            }
            let mut start = started.lock().unwrap_or_else(|e| e.into_inner());
            if count == 0 {
                *start = std::time::Instant::now();
            }
            let elapsed = start.elapsed();
            if elapsed >= timeout {
                return 0;
            }
            let millis = 1_u64 << u32::try_from(count.clamp(0, 5)).unwrap_or(0);
            std::thread::sleep(
                std::time::Duration::from_millis(millis.min(25))
                    .min(timeout.saturating_sub(elapsed)),
            );
            i32::from(!token.is_cancelled())
        })));
        let conn = Connection::new(inner, cancel);
        let database = Self {
            conn,
            _database: db,
        };
        if let Some(max) = opts.max_supported_version {
            let found = database.user_version()?;
            if found > max {
                return Err(SqlitexError::FutureSchemaVersion {
                    found,
                    max_supported: max,
                });
            }
        }
        if opts.enable_foreign_keys {
            database.conn.pragma_update(None, "foreign_keys", true)?;
        }
        if writable && opts.enable_wal {
            let mode: String = database
                .conn
                .query_row("PRAGMA journal_mode = WAL", (), |r| r.get(0))?;
            if !mode.eq_ignore_ascii_case("wal") {
                return Err(SqlitexError::MissingFeature("wal"));
            }
            database.conn.pragma_update(None, "synchronous", "NORMAL")?;
        }
        super::verify_features(&database.conn, opts.require_jsonb)?;
        if let Some(after_open) = &opts.after_open {
            after_open(&database.conn)?;
        }
        Ok(database)
    }
    pub fn connection(&self) -> &Connection {
        &self.conn
    }
    pub fn connection_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }
    pub fn interrupt_handle(&self) -> Arc<::turso::core::Connection> {
        Arc::clone(&self.conn.inner)
    }
    pub fn user_version(&self) -> Result<u32, SqlitexError> {
        self.conn
            .pragma_query_value(None, "user_version", |r| r.get(0))
    }
    pub fn journal_mode(&self) -> Result<String, SqlitexError> {
        self.conn
            .pragma_query_value(None, "journal_mode", |r| r.get(0))
    }
    pub fn table_names(&self) -> Result<Vec<String>, SqlitexError> {
        let mut stmt = self
            .conn
            .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")?;
        let rows = stmt.query_map((), |r| r.get(0))?;
        rows.collect()
    }
    pub fn with_transaction<T, E: From<SqlitexError>>(
        &mut self,
        behavior: TransactionBehavior,
        f: impl FnOnce(&mut Txn<'_>) -> Result<T, E>,
    ) -> Result<T, E> {
        let mut tx = self
            .conn
            .transaction_with_behavior(behavior)
            .map_err(E::from)?;
        let result = f(&mut tx)?;
        tx.commit().map_err(E::from)?;
        Ok(result)
    }
    pub fn close(self) -> Result<(), SqlitexError> {
        self.conn.inner.close().map_err(Into::into)
    }
}

#[cfg(test)]
mod schema_retry_tests {
    use super::{Database, PREPARE_SCHEMA_FAILURES};
    use crate::turso::{SqliteOptions, SqlitexError};
    use tokio_util::sync::CancellationToken;

    #[test]
    fn prepare_schema_change_fails_closed_in_transaction_and_retries_in_autocommit() {
        let opts = SqliteOptions {
            enable_wal: false,
            multiprocess_wal: false,
            require_jsonb: false,
            ..SqliteOptions::default()
        };
        let db = Database::open_in_memory(&opts, CancellationToken::new()).unwrap();
        let conn = db.connection();
        conn.execute_batch("BEGIN").unwrap();
        PREPARE_SCHEMA_FAILURES.with(|count| count.set(2));
        assert!(matches!(
            conn.prepare("SELECT 1"),
            Err(SqlitexError::SchemaChanged)
        ));
        PREPARE_SCHEMA_FAILURES.with(|count| assert_eq!(count.replace(0), 1));
        conn.execute_batch("ROLLBACK").unwrap();
        PREPARE_SCHEMA_FAILURES.with(|count| count.set(3));
        assert!(conn.prepare("SELECT 1").is_ok());
        PREPARE_SCHEMA_FAILURES.with(|count| count.set(4));
        assert!(matches!(
            conn.prepare("SELECT 1"),
            Err(SqlitexError::SchemaChanged)
        ));
        PREPARE_SCHEMA_FAILURES.with(|count| assert_eq!(count.replace(0), 0));
    }
}
