//! Local session database and its execution-lock registry.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_graphql::execution::{ExecutionPrincipal, SessionExecutionLockRegistry};
use noko_store_sqlite::SqliteStore;

use super::{Composition, config::ConfigAdmissionError};

/// The owner identity for local host session operations.
pub(crate) fn local_session_owner() -> ExecutionPrincipal {
    ExecutionPrincipal::local_host_owner()
}

pub(crate) fn local_session_owner_id() -> String {
    local_session_owner().id().to_owned()
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum SessionStoreError {
    #[error("session store path is not a directory: {0}")]
    NotADirectory(PathBuf),
    #[error(transparent)]
    Config(#[from] ConfigAdmissionError),
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Store(#[from] noko_session::StoreError),
}

pub(crate) struct LocalSessionStore {
    pub(crate) store: Arc<SqliteStore>,
    pub(crate) locks: Arc<SessionExecutionLockRegistry>,
    pub(crate) database_path: PathBuf,
}

impl LocalSessionStore {
    /// Open the single configured SQLite database (`[paths].database`) from `config.toml`.
    pub(crate) fn open_configured(ctx: &Composition) -> Result<Self, SessionStoreError> {
        let db_path = ctx.runtime_config()?.paths.database.clone();
        Self::open_db_file(&db_path)
    }

    /// Open a specific SQLite database file path using the parameterized gen-15 opener.
    pub(crate) fn open_db_file(db_path: &Path) -> Result<Self, SessionStoreError> {
        let parent = db_path
            .parent()
            .ok_or(noko_fsafe::FsafeError::InvalidPath)?;
        noko_fsafe::ensure_private_dir(parent, &Default::default())?;
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open_db_file(db_path)?,
        ));
        let lock_dir = parent.join(".noko/session-locks");
        noko_fsafe::ensure_private_dir(&lock_dir, &Default::default())?;
        let locks = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, false, None)?,
            db_path.to_path_buf(),
        ));
        Ok(Self {
            store,
            locks,
            database_path: db_path.to_path_buf(),
        })
    }

    /// Transitional Wave-2 shim: delegates `None` to `open_configured(ctx)`.
    pub(crate) fn open(path: Option<&Path>, ctx: &Composition) -> Result<Self, SessionStoreError> {
        let Some(path) = path else {
            return Self::open_configured(ctx);
        };
        let dir = if path.is_absolute() {
            path.to_path_buf()
        } else {
            ctx.cwd.join(path)
        };
        let looks_like_database = dir
            .extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| {
                ["db", "sqlite", "sqlite3"]
                    .iter()
                    .any(|suffix| ext.eq_ignore_ascii_case(suffix))
            });
        if looks_like_database || matches!(std::fs::metadata(&dir), Ok(meta) if meta.is_file()) {
            return Err(SessionStoreError::NotADirectory(dir));
        }
        Self::open_db_file(&dir.join("runtime-message-log.sqlite"))
    }

    #[allow(dead_code)]
    #[must_use]
    pub(crate) fn database_path(&self) -> &Path {
        &self.database_path
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(root: &Path) -> Composition {
        Composition::from_parts(
            Default::default(),
            Default::default(),
            root.into(),
            root.into(),
            root.join("app"),
            root.join("noko"),
        )
    }

    #[test]
    fn session_store_rejects_file_path() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let file = root.join("file");
        std::fs::write(&file, b"test").unwrap();
        let ctx = context(&root);
        for path in [
            &file,
            &root.join("missing.db"),
            &root.join("missing.sqlite"),
            &root.join("missing.sqlite3"),
        ] {
            assert!(matches!(
                LocalSessionStore::open(Some(path), &ctx),
                Err(SessionStoreError::NotADirectory(_))
            ));
        }
    }

    #[test]
    fn session_store_creates_private_dir() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let ctx = context(&root);
        let store = LocalSessionStore::open_configured(&ctx).unwrap();
        let expected_db = root.join(".noko/nokoapp/sessions/runtime-message-log.sqlite");
        assert_eq!(store.database_path(), expected_db.as_path());
        let dir = expected_db.parent().unwrap();
        for path in [dir, &dir.join(".noko/session-locks")] {
            assert_eq!(
                std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
                0o700
            );
        }
        assert!(expected_db.is_file());
    }
}
