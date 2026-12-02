#[derive(Debug, thiserror::Error)]
pub enum KnowledgeError {
    #[error("sqlite helper error: {0}")]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error("database error: {0}")]
    Database(#[from] rusqlite::Error),
    #[error("filesystem error: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("serialization error: {0}")]
    Serialization(#[from] serde_json::Error),
    #[error("note not found")]
    NotFound,
    #[error("note is protected")]
    Protected,
    #[error("revision mismatch")]
    StaleRevision,
    #[error("invalid input: {0}")]
    Invalid(&'static str),
    #[error("store lock poisoned")]
    LockPoisoned,
}
pub type Result<T> = std::result::Result<T, KnowledgeError>;
