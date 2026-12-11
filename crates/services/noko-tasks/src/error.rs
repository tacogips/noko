#[derive(Debug, thiserror::Error)]
pub enum TaskError {
    #[error("invalid topic id")]
    InvalidTopicId,
    #[error("cycle detected")]
    CycleDetected,
    #[error("location limit exceeded")]
    LocationLimitExceeded,
    #[error("topic cannot be a child")]
    TopicCannotBeChild,
    #[error("comment already promoted")]
    AlreadyPromoted,
    #[error("item not found")]
    NotFound,
    #[error("revision mismatch")]
    RevisionConflict,
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("store lock poisoned")]
    LockPoisoned,
    #[error("another task store owns the outbox authority")]
    OutboxAuthorityHeld,
    #[error("outbox authority lock: {0}")]
    OutboxAuthorityIo(#[source] std::io::Error),
    #[error("outbox authority lock: {0}")]
    OutboxAuthorityLock(#[from] noko_flock::FlockError),
    #[error(transparent)]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
