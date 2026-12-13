#![forbid(unsafe_code)]
/// Errors from the search index and its source stores.
#[derive(Debug, thiserror::Error)]
pub enum SearchError {
    #[error("index error: {0}")]
    Tantivy(#[from] tantivy::TantivyError),
    #[error("index directory error: {0}")]
    OpenDirectory(#[from] tantivy::directory::error::OpenDirectoryError),
    #[error("task store error: {0}")]
    Tasks(#[from] noko_tasks::TaskError),
    #[error("query error: {0}")]
    Query(#[from] tantivy::query::QueryParserError),
    #[error("database error: {0}")]
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
    #[error("filesystem error: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("memory store error: {0}")]
    Memory(#[from] noko_memory::store::MemoryError),
    #[error("knowledge store error: {0}")]
    Knowledge(#[from] noko_knowledge::KnowledgeError),
    #[error("timed out waiting for search index lifecycle lock")]
    LockTimeout,
    #[error("invalid search data: {0}")]
    Invalid(&'static str),
}
/// Search operation result.
pub type Result<T> = std::result::Result<T, SearchError>;
