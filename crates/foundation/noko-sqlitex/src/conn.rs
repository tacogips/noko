use crate::{OpenMode, SqliteOptions, SqlitexError, verify_features};
use rusqlite::{Connection, OpenFlags, Params, Row, Statement, Transaction, TransactionBehavior};
use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

pub struct Database {
    conn: Connection,
    cancel: CancellationToken,
    finishing: Arc<AtomicBool>,
}
pub struct Txn<'conn> {
    pub(crate) inner: Transaction<'conn>,
    cancel: CancellationToken,
}
impl Txn<'_> {
    pub fn connection(&self) -> &Connection {
        &self.inner
    }
    pub fn as_raw(&self) -> &Transaction<'_> {
        &self.inner
    }
    pub fn execute<P: Params>(&self, sql: &str, params: P) -> Result<usize, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.inner
            .execute(sql, params)
            .map_err(|e| map_error(e, &self.cancel))
    }
    pub fn query_row<T, P: Params, F: FnOnce(&Row<'_>) -> rusqlite::Result<T>>(
        &self,
        sql: &str,
        params: P,
        f: F,
    ) -> Result<T, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.inner
            .query_row(sql, params, f)
            .map_err(|e| map_error(e, &self.cancel))
    }
    pub fn prepare(&self, sql: &str) -> Result<Statement<'_>, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.inner
            .prepare(sql)
            .map_err(|e| map_error(e, &self.cancel))
    }
    /// Prepares a cached statement after checking for cancellation.
    pub fn prepare_cached(&self, sql: &str) -> Result<rusqlite::CachedStatement<'_>, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.inner
            .prepare_cached(sql)
            .map_err(|e| map_error(e, &self.cancel))
    }
}
const PROGRESS_OPS: i32 = 1_000;

struct Finishing<'a>(&'a AtomicBool);

impl<'a> Finishing<'a> {
    fn new(flag: &'a AtomicBool) -> Self {
        flag.store(true, Ordering::Release);
        Self(flag)
    }
}

impl Drop for Finishing<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}
impl Database {
    pub fn open(
        path: &Path,
        mode: OpenMode,
        opts: &SqliteOptions,
        cancel: CancellationToken,
    ) -> Result<Self, SqlitexError> {
        if cancel.is_cancelled() {
            return Err(SqlitexError::Cancelled);
        }
        let existing = match std::fs::symlink_metadata(path) {
            Ok(meta) => {
                if opts.nofollow && meta.file_type().is_symlink() {
                    return Err(SqlitexError::SymlinkRejected(path.to_path_buf()));
                }
                true
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
            Err(e) => return Err(e.into()),
        };
        let nofollow = if opts.nofollow {
            OpenFlags::SQLITE_OPEN_NOFOLLOW
        } else {
            OpenFlags::empty()
        };
        let writable = mode == OpenMode::ReadWriteCreate;
        let ro = OpenFlags::SQLITE_OPEN_READ_ONLY | nofollow;
        let rw = OpenFlags::SQLITE_OPEN_READ_WRITE | nofollow;
        if writable
            && existing
            && let Some(max) = opts.max_supported_version
        {
            let mut preflight = Connection::open_with_flags(path, ro)?;
            install_busy_handler(&mut preflight, opts, &cancel)?;
            admit(&preflight, max, &cancel)?;
        }
        if writable && let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(parent)?;
        }
        let mut conn = match mode {
            OpenMode::ReadWriteCreate => {
                Connection::open_with_flags(path, rw | OpenFlags::SQLITE_OPEN_CREATE)?
            }
            OpenMode::StrictReadOnly => read_checked(path, ro, opts, &cancel)?,
            OpenMode::ImmutableReadOnly => immutable_read_checked(path, ro, opts, &cancel, false)?,
            OpenMode::ReadOnly => match read_checked(path, ro, opts, &cancel) {
                Ok(c) => c,
                Err(SqlitexError::Sqlite(rusqlite::Error::SqliteFailure(e, _)))
                    if existing && e.code == rusqlite::ErrorCode::CannotOpen =>
                {
                    Connection::open_with_flags(path, rw)?
                }
                Err(e) => return Err(e),
            },
            OpenMode::StrictReadOnlyImmutableFallback => {
                match read_checked(path, ro, opts, &cancel) {
                    Ok(c) => c,
                    Err(e) => {
                        let mut sidecar = path.as_os_str().to_os_string();
                        sidecar.push("-wal");
                        if !existing
                            || Path::new(&sidecar).try_exists()?
                            || matches!(e, SqlitexError::Cancelled)
                        {
                            return Err(e);
                        }
                        immutable_read_checked(path, ro, opts, &cancel, true)?
                    }
                }
            }
        };
        if !writable && let Some(max) = opts.max_supported_version {
            admit(&conn, max, &cancel)?;
        }
        let finishing = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&finishing);
        let token = cancel.clone();
        conn.progress_handler(
            PROGRESS_OPS,
            Some(move || !flag.load(Ordering::Acquire) && token.is_cancelled()),
        )?;
        let mut db = Self {
            conn,
            cancel,
            finishing,
        };
        db.initialize(opts, writable, !existing)?;
        Ok(db)
    }
    fn initialize(
        &mut self,
        opts: &SqliteOptions,
        writable: bool,
        new: bool,
    ) -> Result<(), SqlitexError> {
        if opts.enable_foreign_keys {
            self.conn.pragma_update(None, "foreign_keys", true)?;
        }
        if writable && new && opts.incremental_auto_vacuum_for_new_file {
            self.conn
                .pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
        }
        self.conn.busy_timeout(Duration::ZERO)?;
        if writable && opts.enable_wal {
            let start = Instant::now();
            loop {
                if self.cancel.is_cancelled() {
                    return Err(SqlitexError::Cancelled);
                }
                match self
                    .conn
                    .query_row("PRAGMA journal_mode = WAL", [], |r| r.get::<_, String>(0))
                {
                    Ok(mode) if mode.eq_ignore_ascii_case("wal") => break,
                    Ok(_) => return Err(SqlitexError::MissingFeature("wal")),
                    Err(e) => match SqlitexError::from(e) {
                        SqlitexError::Busy if start.elapsed() < opts.busy_timeout => {
                            thread::sleep(Duration::from_millis(10))
                        }
                        other => return Err(other),
                    },
                }
            }
        }
        install_busy_handler(&mut self.conn, opts, &self.cancel)?;
        check_cancel(&self.cancel)?;
        verify_features(&self.conn, opts.require_jsonb, opts.require_fts5)?;
        if let Some(hook) = &opts.after_open {
            hook(&self.conn)?;
        }
        Ok(())
    }
    pub fn with_transaction<T, E: From<SqlitexError>>(
        &mut self,
        behavior: TransactionBehavior,
        f: impl FnOnce(&mut Txn<'_>) -> Result<T, E>,
    ) -> Result<T, E> {
        if self.cancel.is_cancelled() {
            return Err(SqlitexError::Cancelled.into());
        }
        let tx = Transaction::new_unchecked(&self.conn, behavior)
            .map_err(|e| E::from(map_error(e, &self.cancel)))?;
        let mut wrapper = Txn {
            inner: tx,
            cancel: self.cancel.clone(),
        };
        let result = f(&mut wrapper);
        let _finishing = Finishing::new(&self.finishing);
        match result {
            Err(error) => {
                let _ = wrapper.inner.rollback();
                Err(error)
            }
            Ok(_value) if self.cancel.is_cancelled() => {
                let _ = wrapper.inner.rollback();
                Err(SqlitexError::Cancelled.into())
            }
            Ok(value) => {
                wrapper
                    .inner
                    .commit()
                    .map_err(|e| E::from(map_error(e, &self.cancel)))?;
                Ok(value)
            }
        }
    }
    pub fn user_version(&self) -> Result<u32, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.conn
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(|e| map_error(e, &self.cancel))
    }
    pub fn journal_mode(&self) -> Result<String, SqlitexError> {
        check_cancel(&self.cancel)?;
        self.conn
            .pragma_query_value(None, "journal_mode", |r| r.get(0))
            .map_err(|e| map_error(e, &self.cancel))
    }
    pub fn table_names(&self) -> Result<Vec<String>, SqlitexError> {
        check_cancel(&self.cancel)?;
        let mut stmt = self
            .conn
            .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
            .map_err(|e| map_error(e, &self.cancel))?;
        stmt.query_map([], |r| r.get(0))
            .map_err(|e| map_error(e, &self.cancel))?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| map_error(e, &self.cancel))
    }
    pub fn connection(&self) -> &Connection {
        &self.conn
    }
    /// Callers must not replace the progress or busy handler, as doing so disables cancellation.
    pub fn connection_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }
    pub fn interrupt_handle(&self) -> rusqlite::InterruptHandle {
        self.conn.get_interrupt_handle()
    }
}

fn map_error(error: rusqlite::Error, cancel: &CancellationToken) -> SqlitexError {
    if cancel.is_cancelled() {
        SqlitexError::Cancelled
    } else {
        error.into()
    }
}

fn check_cancel(cancel: &CancellationToken) -> Result<(), SqlitexError> {
    if cancel.is_cancelled() {
        Err(SqlitexError::Cancelled)
    } else {
        Ok(())
    }
}

fn busy_backoff(count: i32, remaining: Duration) -> Duration {
    Duration::from_millis(1_u64 << count.clamp(0, 5))
        .min(Duration::from_millis(25))
        .min(remaining)
}

fn install_busy_handler(
    conn: &mut Connection,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
) -> Result<(), SqlitexError> {
    if !opts.wait_for_locks {
        conn.busy_timeout(Duration::ZERO)?;
        return Ok(());
    }
    let cancel = cancel.clone();
    let timeout = opts.busy_timeout;
    let mut start = Instant::now();
    conn.busy_handler(Some(move |count| {
        if count == 0 {
            start = Instant::now();
        }
        if cancel.is_cancelled() {
            return false;
        }
        let remaining = timeout.saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return false;
        }
        thread::sleep(busy_backoff(count, remaining));
        !cancel.is_cancelled()
    }))?;
    Ok(())
}
fn read_checked(
    path: &Path,
    flags: OpenFlags,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
) -> Result<Connection, SqlitexError> {
    let mut conn = Connection::open_with_flags(path, flags)?;
    install_busy_handler(&mut conn, opts, cancel)?;
    conn.query_row("SELECT count(*) FROM sqlite_schema", [], |_| Ok(()))
        .map_err(|e| map_error(e, cancel))?;
    Ok(conn)
}
fn immutable_read_checked(
    path: &Path,
    flags: OpenFlags,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
    legacy_lossy: bool,
) -> Result<Connection, SqlitexError> {
    let absolute = std::fs::canonicalize(path)?;
    #[cfg(unix)]
    let bytes = {
        use std::os::unix::ffi::OsStrExt;
        if legacy_lossy {
            absolute.to_string_lossy().as_bytes().to_vec()
        } else {
            absolute.as_os_str().as_bytes().to_vec()
        }
    };
    #[cfg(not(unix))]
    let bytes = {
        let _ = legacy_lossy;
        absolute.to_string_lossy().as_bytes().to_vec()
    };
    let encoded = bytes
        .into_iter()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect::<String>();
    let mut conn = Connection::open_with_flags(
        format!("file:{encoded}?mode=ro&immutable=1"),
        flags | OpenFlags::SQLITE_OPEN_URI,
    )?;
    install_busy_handler(&mut conn, opts, cancel)?;
    conn.query_row("SELECT count(*) FROM sqlite_schema", [], |_| Ok(()))
        .map_err(|e| map_error(e, cancel))?;
    Ok(conn)
}

fn admit(conn: &Connection, max: u32, cancel: &CancellationToken) -> Result<(), SqlitexError> {
    let found: u32 = conn
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .map_err(|e| map_error(e, cancel))?;
    if found > max {
        Err(SqlitexError::FutureSchemaVersion {
            found,
            max_supported: max,
        })
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_backoff_sequence() {
        let delays: Vec<_> = (0..=7)
            .map(|count| busy_backoff(count, Duration::from_secs(1)).as_millis())
            .collect();
        assert_eq!(delays, [1, 2, 4, 8, 16, 25, 25, 25]);
        assert_eq!(
            busy_backoff(4, Duration::from_millis(3)),
            Duration::from_millis(3)
        );
        assert_eq!(
            busy_backoff(-1, Duration::from_secs(1)),
            Duration::from_millis(1)
        );
    }
}
