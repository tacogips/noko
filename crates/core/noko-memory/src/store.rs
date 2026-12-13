#![forbid(unsafe_code)]
//! Per-identifier memory records and access references.
use noko_clock::Clock;
use rusqlite::{Connection, OpenFlags, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    path::{Path, PathBuf},
    time::Duration,
};

/// Validated name of one isolated memory database.
#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub struct MemoryId(String);
impl MemoryId {
    /// Reject traversal, separators, empty names and other nonportable components.
    pub fn new(value: impl Into<String>) -> Result<Self, MemoryError> {
        let value = value.into();
        if value.is_empty()
            || value.contains("..")
            || !value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        {
            return Err(MemoryError::InvalidId);
        }
        Ok(Self(value))
    }
    /// Return the validated identifier.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Metadata associated with one memory.
pub type MemoryMetadata = Value;
/// Persisted memory entry with its workflow linkage.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MemoryEntry {
    pub workflow_id: String,
    pub data: Value,
}
/// Optional workflow constraint for loads.
#[derive(Clone, Debug, Default)]
pub struct MemoryQuery {
    pub workflow_id: Option<String>,
}
/// Literal substring query for memory data.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SearchQuery {
    pub text: String,
    pub workflow_id: Option<String>,
}
impl SearchQuery {
    /// Construct a literal search query.
    #[must_use]
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            workflow_id: None,
        }
    }
    /// Limit candidates to one workflow.
    #[must_use]
    pub fn with_workflow(mut self, workflow_id: impl Into<String>) -> Self {
        self.workflow_id = Some(workflow_id.into());
        self
    }
}
/// Port for retrieving indexed memory candidates.
pub trait MemoryTextSearcher {
    fn search_memory_entries(
        &mut self,
        store: &MemoryStore<'_>,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> Result<Vec<EntryId>, MemoryError>;
}
/// Identifier of a saved entry.
pub type EntryId = i64;

/// Memory store failure.
#[derive(Debug, thiserror::Error)]
pub enum MemoryError {
    #[error("invalid memory identifier")]
    InvalidId,
    #[error("unsupported memory schema version: {0}")]
    UnsupportedSchema(i64),
    #[error("filesystem error: {0}")]
    Io(#[from] std::io::Error),
    #[error("database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("invalid memory JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid or excessive memory query: {0}")]
    Query(String),
}

/// True when the database holds no schema objects and no version stamp.
fn is_empty_database(conn: &Connection) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT (SELECT user_version FROM pragma_user_version)=0 AND NOT EXISTS(SELECT 1 FROM sqlite_schema)",
        [],
        |row| row.get(0),
    )
}

/// Memory databases within a caller-supplied root and clock.
pub struct MemoryStore<'a> {
    root: PathBuf,
    clock: &'a dyn Clock,
}
impl<'a> MemoryStore<'a> {
    /// Construct a store without touching the filesystem.
    #[must_use]
    pub fn new(root: &Path, clock: &'a dyn Clock) -> Self {
        Self {
            root: root.to_owned(),
            clock,
        }
    }
    fn path(&self, id: &MemoryId) -> PathBuf {
        self.root.join(format!("{}.sqlite", id.as_str()))
    }
    fn open(&self, id: &MemoryId, create: bool) -> Result<Option<Connection>, MemoryError> {
        let path = self.path(id);
        if create {
            std::fs::create_dir_all(&self.root)?;
        } else if let Err(error) = std::fs::symlink_metadata(&path) {
            return if error.kind() == std::io::ErrorKind::NotFound {
                Ok(None)
            } else {
                Err(error.into())
            };
        }
        // Never decide "new" from a filesystem probe: concurrent creators would
        // disagree with the database. SQLite creates the file; the schema state is
        // decided below under the write lock.
        let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
        if create {
            flags |= OpenFlags::SQLITE_OPEN_CREATE;
        }
        let mut conn = Connection::open_with_flags(&path, flags)?;
        conn.busy_timeout(Duration::from_millis(5_000))?;
        conn.pragma_update(None, "foreign_keys", true)?;
        // These settings cannot change inside a transaction. They are applied only
        // to a database that still looks empty, and are harmless if a peer wins.
        if create && is_empty_database(&conn)? {
            conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
            conn.pragma_update(None, "journal_mode", "DELETE")?;
        }
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version: i64 = tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            9 => {}
            8 => changes::migrate_v8_to_v9(&tx)?,
            7 => {
                records::schema(&tx)?;
                history::migrate(&tx, id.as_str())?;
                changes::migrate_v8_to_v9(&tx)?;
            }
            0 if is_empty_database(&tx)? => {
                if !create {
                    // A peer has created the file but not yet published a schema.
                    return Ok(None);
                }
                crate::schema::create(&tx)?;
                changes::migrate_v8_to_v9(&tx)?;
            }
            other => return Err(MemoryError::UnsupportedSchema(other)),
        }
        tx.commit()?;
        Ok(Some(conn))
    }
    /// Register metadata for a memory.
    pub fn register_metadata(
        &self,
        id: &MemoryId,
        metadata: &MemoryMetadata,
    ) -> Result<(), MemoryError> {
        let conn = self.open(id, true)?.ok_or(MemoryError::InvalidId)?;
        conn.execute("INSERT INTO memory_metadata(id,data) VALUES(?1,?2) ON CONFLICT(id) DO UPDATE SET data=excluded.data", params![id.as_str(), serde_json::to_string(metadata)?])?;
        Ok(())
    }
    /// Append an entry and return its identifier.
    pub fn save(&self, id: &MemoryId, entry: &MemoryEntry) -> Result<EntryId, MemoryError> {
        let mut conn = self.open(id, true)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // `search` matches this text literally, so its key order is observable.
        let mut data = entry.data.clone();
        data.sort_all_objects();
        tx.execute(
            "INSERT INTO memory_entries(workflow_id,data) VALUES(?1,?2)",
            params![entry.workflow_id, serde_json::to_string(&data)?],
        )?;
        let entry_id = tx.last_insert_rowid();
        changes::append(
            &tx,
            entry_id,
            MemoryChangeOp::Upsert,
            &self.clock.now().to_rfc3339(),
        )?;
        tx.commit()?;
        Ok(entry_id)
    }
    fn read_matching(
        &self,
        id: &MemoryId,
        workflow: Option<&str>,
    ) -> Result<Vec<MemoryEntry>, MemoryError> {
        let Some(mut conn) = self.open(id, false)? else {
            return Ok(Vec::new());
        };
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut selected = Vec::new();
        {
            let mut statement =
                tx.prepare("SELECT id,workflow_id,data FROM memory_entries ORDER BY id")?;
            let mut rows = statement.query([])?;
            while let Some(row) = rows.next()? {
                let entry_id: i64 = row.get(0)?;
                let workflow_id: String = row.get(1)?;
                let data: String = row.get(2)?;
                if workflow.is_some_and(|filter| filter != workflow_id) {
                    continue;
                }
                selected.push((
                    entry_id,
                    MemoryEntry {
                        workflow_id,
                        data: serde_json::from_str(&data)?,
                    },
                ));
            }
        }
        let now = self.clock.now().to_rfc3339();
        {
            let mut insert = tx.prepare(
                "INSERT INTO memory_entry_references(entry_id,referenced_at) VALUES(?1,?2)",
            )?;
            for (entry_id, _) in &selected {
                insert.execute(params![entry_id, now])?;
            }
        }
        tx.commit()?;
        Ok(selected.into_iter().map(|(_, entry)| entry).collect())
    }
    /// Load entries matching the query and record references.
    pub fn load(
        &self,
        id: &MemoryId,
        query: &MemoryQuery,
    ) -> Result<Vec<MemoryEntry>, MemoryError> {
        self.read_matching(id, query.workflow_id.as_deref())
    }
    /// Load entries from all workflows and record references.
    pub fn load_all_workflows(&self, id: &MemoryId) -> Result<Vec<MemoryEntry>, MemoryError> {
        self.read_matching(id, None)
    }
    /// Search entries by literal serialized-data substring and record references.
    pub fn search(
        &self,
        id: &MemoryId,
        query: &SearchQuery,
        searcher: &mut dyn MemoryTextSearcher,
    ) -> Result<Vec<MemoryEntry>, MemoryError> {
        let candidates = searcher.search_memory_entries(self, id, query)?;
        self.load_entries_and_record_references(
            id,
            &candidates,
            query.workflow_id.as_deref(),
            &query.text,
        )
    }
}

mod changes;
pub use changes::{MemoryChange, MemoryChangeOp, MemoryEntryRecord};

/// Workflow-scoped durable record APIs.
pub mod records;

mod history;
pub use history::{RecordVersion, RetirementScope};

/// Atomic snapshot operations.
pub mod snapshot;

/// Durable scoped FIFO operations.
pub mod queue;
