//! Exclusive session execution locks and retirement admission.
use noko_flock::{LockFile, LockMode};
use noko_fsafe::Root;
use noko_sqlitex::turso::params;
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
use std::{
    fs::File,
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

/// Failure to acquire or validate an execution lock.
#[derive(Debug, thiserror::Error)]
pub enum ExecutionLockError {
    #[error("invalid session identifier")]
    InvalidSession,
    #[error("session is retired")]
    RetiredSession,
    #[error("session messages are retired")]
    MessagesRetired,
    #[error("session execution is locked")]
    Contended,
    #[error("lock identity changed repeatedly")]
    IdentityChanged,
    #[error("pending cleanup roots do not match")]
    PendingRootsMismatch,
    #[error(transparent)]
    Fs(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Flock(#[from] noko_flock::FlockError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
}

/// Holds both original and lock descriptors until release.
pub struct SessionExecutionLock {
    lock: LockFile,
    _file: File,
}
impl Drop for SessionExecutionLock {
    fn drop(&mut self) {
        let _ = self.lock.unlock();
    }
}

/// Registry bound to a pinned execution-lock directory and runtime database.
pub struct SessionExecutionLockRegistry {
    locks_root: Root,
    database: PathBuf,
}
impl SessionExecutionLockRegistry {
    /// Bind to an already existing lock directory.
    pub fn new(locks_root: Root, database: impl Into<PathBuf>) -> Self {
        Self {
            locks_root,
            database: database.into(),
        }
    }

    pub(crate) fn database(&self) -> &Path {
        &self.database
    }

    pub(crate) fn locks_root(&self) -> &Root {
        &self.locks_root
    }

    /// Acquire a lock for a session that has not been retired.
    pub fn acquire(
        &self,
        session_id: &str,
        allow_messages_retired: bool,
    ) -> Result<SessionExecutionLock, ExecutionLockError> {
        let guard = self.acquire_file(session_id)?;
        check_retirement(&self.database, session_id, allow_messages_retired)?;
        Ok(guard)
    }

    /// Acquire a retired session only for a verified pending cleanup.
    pub(crate) fn acquire_pending(
        &self,
        session_id: &str,
        artifact_root: &str,
        memory_root: &str,
    ) -> Result<SessionExecutionLock, ExecutionLockError> {
        let guard = self.acquire_file(session_id)?;
        let db = Database::open(
            &self.database,
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new(),
        )?;
        let valid: bool = db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM session_retention_tombstones WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2 AND memory_root=?3)",
            params![session_id, artifact_root, memory_root],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )?;
        if !valid {
            return Err(ExecutionLockError::PendingRootsMismatch);
        }
        Ok(guard)
    }

    pub(crate) fn acquire_file(
        &self,
        session_id: &str,
    ) -> Result<SessionExecutionLock, ExecutionLockError> {
        if session_id.is_empty()
            || session_id == "."
            || session_id == ".."
            || session_id.contains('/')
            || session_id.contains('\0')
        {
            return Err(ExecutionLockError::InvalidSession);
        }
        let name = format!("{session_id}.lock");
        for _ in 0..8 {
            let (file, opened) = self.locks_root.open_lock_file(&name, 0o600)?;
            let lock = LockFile::from_file(file.try_clone()?);
            if !lock.try_lock(LockMode::Exclusive)? {
                return Err(ExecutionLockError::Contended);
            }
            match self.locks_root.stat_at(&name) {
                Ok(current)
                    if current.info.identity == opened.identity
                        && current.info.kind == opened.kind =>
                {
                    return Ok(SessionExecutionLock { lock, _file: file });
                }
                _ => {
                    lock.unlock()?;
                }
            }
        }
        Err(ExecutionLockError::IdentityChanged)
    }
}

fn check_retirement(
    path: &Path,
    session_id: &str,
    allow_messages: bool,
) -> Result<(), ExecutionLockError> {
    if !path.try_exists()? {
        return Ok(());
    }
    let db = Database::open(
        path,
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )?;
    let conn = db.connection();
    for (table, messages) in [
        ("session_retention_tombstones", false),
        ("session_message_retention_tombstones", true),
    ] {
        if messages && allow_messages {
            continue;
        }
        let exists: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
            params![table],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )?;
        if exists {
            let retired: bool = conn.query_row(
                &format!("SELECT EXISTS(SELECT 1 FROM {table} WHERE session_id=?1)"),
                params![session_id],
                |r| r.get::<_, i64>(0).map(|v| v != 0),
            )?;
            if retired {
                return Err(if messages {
                    ExecutionLockError::MessagesRetired
                } else {
                    ExecutionLockError::RetiredSession
                });
            }
        }
    }
    Ok(())
}
