//! Admission of a session store before retention reads or changes it.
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
         migrated. To migrate it to Noko (irreversible), make the directory mode 0700 and the \
         database files mode 0600, run `noko session list --session-store <directory>`, then \
         run gc with that directory",
        .store.display()
    )]
    RielaGeneration13 { store: PathBuf },
    #[error(
        "session store keeps its runtime database in a subdirectory: pass --session-store {}; \
         nothing was removed",
        .store.display()
    )]
    NestedDatabase { store: PathBuf },
    #[error("cannot inspect session store {}: {source}", .store.display())]
    Inspect { store: PathBuf, source: StoreError },
    #[error("cannot inspect session store {}: {source}", .store.display())]
    Query {
        store: PathBuf,
        source: rusqlite::Error,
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

fn is_riela_generation13(store: &Path) -> Result<bool, StoreLayoutError> {
    let db = noko_store_sqlite::schema::open_strict_read_only(store).map_err(|source| {
        StoreLayoutError::Inspect {
            store: store.to_owned(),
            source,
        }
    })?;
    db.connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('workflow_runtime_snapshots') WHERE name='workflow_execution_id')",
            [],
            |row| row.get(0),
        )
        .map_err(|source| StoreLayoutError::Query {
            store: store.to_owned(),
            source,
        })
}
