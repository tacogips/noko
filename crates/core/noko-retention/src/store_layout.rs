//! Admission of a session store before retention reads or changes it.
#![forbid(unsafe_code)]
use noko_session::store::StoreError;
use std::path::{Path, PathBuf};

const DATABASE: &str = "runtime-message-log.sqlite";
/// Directory in which Riela keeps its runtime database below a session store.
const NESTED: &str = "runtime-records";

/// A session store that retention may process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StoreLayout {
    /// No runtime database exists, so there is nothing to retain.
    Absent,
    /// A database with Noko's runtime layout.
    Noko,
}

/// Why retention refuses a session store.
#[derive(Debug, thiserror::Error)]
pub enum StoreLayoutError {
    #[error(
        "unsupported Riela session store layout (generation 13): {}; nothing was removed or \
         migrated. The storage engine cannot load its stored generated columns, so this \
         store cannot be migrated in place; keep using Riela for it or move its sessions out",
        .store.display()
    )]
    RielaGeneration13 { store: PathBuf },
    #[error(
        "session store keeps its runtime database in a subdirectory: configure [paths].database \
         in ~/.config/noko/config.toml to point to the database under {}; nothing was removed",
        .store.display()
    )]
    NestedDatabase { store: PathBuf },
    #[error("cannot inspect session store {}: {source}", .store.display())]
    Inspect { store: PathBuf, source: StoreError },
    #[error("cannot inspect session store {}: {source}", .store.display())]
    Query {
        store: PathBuf,
        source: noko_sqlitex::turso::SqlitexError,
    },
    #[error("cannot inspect session store {}: {source}", .store.display())]
    Io {
        store: PathBuf,
        source: std::io::Error,
    },
}

/// Inspect without creating files, taking locks, or migrating.
pub fn admit(session_store: &Path) -> Result<StoreLayout, StoreLayoutError> {
    if exists(session_store)? {
        return if is_riela_generation13(session_store)? {
            Err(StoreLayoutError::RielaGeneration13 {
                store: session_store.to_owned(),
            })
        } else {
            Ok(StoreLayout::Noko)
        };
    }
    let nested = session_store.join(NESTED);
    if exists(&nested)? {
        return Err(if is_riela_generation13(&nested)? {
            StoreLayoutError::RielaGeneration13 { store: nested }
        } else {
            StoreLayoutError::NestedDatabase { store: nested }
        });
    }
    Ok(StoreLayout::Absent)
}

fn exists(store: &Path) -> Result<bool, StoreLayoutError> {
    store
        .join(DATABASE)
        .try_exists()
        .map_err(|source| StoreLayoutError::Io {
            store: store.to_owned(),
            source,
        })
}

/// Inspect a configured database file without creating or migrating it.
pub fn admit_db_file(db_path: &Path) -> Result<StoreLayout, StoreLayoutError> {
    if db_path.is_absolute()
        && let Some(parent) = db_path.parent()
    {
        match std::fs::symlink_metadata(parent) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(StoreLayout::Absent);
            }
            Err(source) => {
                return Err(StoreLayoutError::Io {
                    store: db_path.to_owned(),
                    source,
                });
            }
            Ok(_) => {}
        }
    }
    let db = match noko_store_sqlite::schema::open_db_file_strict_read_only(db_path) {
        Ok(db) => db,
        Err(StoreError::NotFound) => return Ok(StoreLayout::Absent),
        Err(source) if is_riela_refusal(&source) => {
            return Err(StoreLayoutError::RielaGeneration13 {
                store: db_path.to_owned(),
            });
        }
        Err(source) => {
            return Err(StoreLayoutError::Inspect {
                store: db_path.to_owned(),
                source,
            });
        }
    };
    if is_riela_connection(db.connection(), db_path)? {
        Err(StoreLayoutError::RielaGeneration13 {
            store: db_path.to_owned(),
        })
    } else {
        Ok(StoreLayout::Noko)
    }
}

/// Riela generation-13 schemas use stored generated columns, which the Turso
/// engine refuses to load; that refusal identifies the layout.
fn is_riela_refusal(error: &StoreError) -> bool {
    matches!(error, StoreError::Backend(message)
        if message.contains("enerated columns"))
}

fn is_riela_generation13(store: &Path) -> Result<bool, StoreLayoutError> {
    let db = match noko_store_sqlite::schema::open_strict_read_only(store) {
        Ok(db) => db,
        Err(source) if is_riela_refusal(&source) => return Ok(true),
        Err(source) => {
            return Err(StoreLayoutError::Inspect {
                store: store.to_owned(),
                source,
            });
        }
    };
    is_riela_connection(db.connection(), store)
}

fn is_riela_connection(
    conn: &noko_sqlitex::turso::Connection,
    store: &Path,
) -> Result<bool, StoreLayoutError> {
    conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('workflow_runtime_snapshots') WHERE name='workflow_execution_id')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(|source| StoreLayoutError::Query {
            store: store.to_owned(),
            source,
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn store_layout_absent_configured_database_does_not_create_parent() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("missing/custom.sqlite");
        assert_eq!(admit_db_file(&path).unwrap(), StoreLayout::Absent);
        assert!(!path.parent().unwrap().exists());
    }

    #[test]
    fn store_layout_existing_configured_database_is_admitted() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.path().join("custom.sqlite");
        drop(noko_store_sqlite::schema::open_db_file(&path).unwrap());
        assert_eq!(admit_db_file(&path).unwrap(), StoreLayout::Noko);
    }

    #[test]
    fn store_layout_diagnostics_point_to_configuration() {
        let path = PathBuf::from("/example");
        let nested = StoreLayoutError::NestedDatabase {
            store: path.clone(),
        }
        .to_string();
        assert!(nested.contains("[paths].database"));
        assert!(!nested.contains("--session-store"));
        // Turso cannot load Riela's generated columns, so no migration is offered.
        let riela = StoreLayoutError::RielaGeneration13 { store: path }.to_string();
        assert!(riela.contains("cannot be migrated"));
        assert!(riela.contains("nothing was removed or migrated"));
        assert!(!riela.contains("--session-store"));
    }
}
