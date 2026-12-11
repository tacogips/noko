//! Local session database and its execution-lock registry.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_app_core::paths::HostPaths;
use noko_graphql::execution::{ExecutionPrincipal, SessionExecutionLockRegistry};
use noko_store_sqlite::SqliteStore;

use super::Composition;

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
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Store(#[from] noko_session::StoreError),
}

pub(crate) struct LocalSessionStore {
    pub(crate) store: Arc<SqliteStore>,
    pub(crate) locks: Arc<SessionExecutionLockRegistry>,
}

impl LocalSessionStore {
    pub(crate) fn open(path: Option<&Path>, ctx: &Composition) -> Result<Self, SessionStoreError> {
        let default = HostPaths {
            app_root: ctx.app_root.clone(),
        }
        .sessions_store_dir();
        let path = path.unwrap_or(&default);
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
        noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
        let store = Arc::new(SqliteStore::from_database(noko_store_sqlite::schema::open(
            &dir,
        )?));
        let lock_dir = dir.join(".noko/session-locks");
        noko_fsafe::ensure_private_dir(&lock_dir, &Default::default())?;
        let locks = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, false, None)?,
            dir.join("runtime-message-log.sqlite"),
        ));
        Ok(Self { store, locks })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(root: &Path) -> Composition {
        Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.into(),
            cwd: root.into(),
            app_root: root.join("app"),
            executable: root.join("noko"),
        }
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
        let _store = LocalSessionStore::open(None, &ctx).unwrap();
        let dir = ctx.app_root.join("sessions");
        for path in [&dir, &dir.join(".noko/session-locks")] {
            assert_eq!(
                std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
                0o700
            );
        }
        assert!(dir.join("runtime-message-log.sqlite").is_file());
    }
}
