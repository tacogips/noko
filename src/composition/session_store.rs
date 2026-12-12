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
    pub(crate) fn open(ctx: &Composition) -> Result<Self, SessionStoreError> {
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

    #[cfg(test)]
    #[must_use]
    pub(crate) fn database_path(&self) -> &Path {
        &self.database_path
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(root: &Path) -> Composition {
        use std::os::unix::fs::PermissionsExt;
        let xdg = root.join("xdg");
        let noko_cfg_dir = xdg.join("noko");
        std::fs::create_dir_all(&noko_cfg_dir).unwrap();
        std::fs::set_permissions(&noko_cfg_dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        let db_path = root.join("data/db/noko.sqlite");
        let cfg_path = noko_cfg_dir.join("config.toml");
        std::fs::write(
            &cfg_path,
            format!(
                "[paths]\ndatabase = {:?}\n",
                db_path.to_string_lossy().as_ref()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&cfg_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let env = [("XDG_CONFIG_HOME".into(), xdg.to_string_lossy().into_owned())].into();
        Composition::from_parts(
            Default::default(),
            env,
            root.into(),
            root.into(),
            root.join("app"),
            root.join("noko"),
        )
    }

    #[test]
    fn session_store_creates_private_dir() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let ctx = context(&root);
        let store = LocalSessionStore::open(&ctx).unwrap();
        let expected_db = root.join("data/db/noko.sqlite");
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
