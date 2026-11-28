use std::path::PathBuf;

#[derive(Debug, thiserror::Error)]
pub enum SqlitexError {
    #[error("cannot open database: {0}")]
    CantOpen(String),
    #[error("database is busy")]
    Busy,
    #[error("operation cancelled")]
    Cancelled,
    #[error("missing SQLite feature: {0}")]
    MissingFeature(&'static str),
    #[error("schema version {found} exceeds supported version {max_supported}")]
    FutureSchemaVersion { found: u32, max_supported: u32 },
    #[error("schema version {found} cannot migrate; minimum supported is {min_supported}")]
    UnmigratableSchemaVersion { found: u32, min_supported: u32 },
    #[error("symlink rejected: {0:?}")]
    SymlinkRejected(PathBuf),
    #[error(transparent)]
    Sqlite(rusqlite::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
impl From<rusqlite::Error> for SqlitexError {
    fn from(error: rusqlite::Error) -> Self {
        match &error {
            rusqlite::Error::SqliteFailure(e, _)
                if e.code == rusqlite::ErrorCode::OperationInterrupted =>
            {
                Self::Cancelled
            }
            rusqlite::Error::SqliteFailure(e, _)
                if e.code == rusqlite::ErrorCode::DatabaseBusy
                    || e.code == rusqlite::ErrorCode::DatabaseLocked =>
            {
                Self::Busy
            }
            _ => Self::Sqlite(error),
        }
    }
}
