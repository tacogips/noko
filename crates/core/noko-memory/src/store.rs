#![forbid(unsafe_code)]
//! Per-identifier memory records and access references.
use crate::sql::Db;
use noko_clock::Clock;
use noko_sqlitex::turso::{Connection, TransactionBehavior, params};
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
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
    #[error("invalid memory JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid or excessive memory query: {0}")]
    Query(String),
}

/// True when the database holds no schema objects and no version stamp.
fn is_empty_database(conn: &Connection) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    conn.query_row(
        "SELECT (SELECT user_version FROM pragma_user_version)=0 AND NOT EXISTS(SELECT 1 FROM sqlite_schema)",
        (),
        |row| row.get::<_, i64>(0),
    )
    .map(|empty| empty != 0)
}

impl From<crate::sql::OpenError> for MemoryError {
    fn from(error: crate::sql::OpenError) -> Self {
        match error {
            crate::sql::OpenError::UnsupportedVersion(version) => Self::UnsupportedSchema(version),
            crate::sql::OpenError::Sqlite(error) => Self::Sqlite(error),
        }
    }
}

/// Schema states `MemoryStore::open` can create or migrate.
const STORE_VERSIONS: crate::sql::SupportedVersions = crate::sql::SupportedVersions {
    min: 7,
    max: 9,
    empty_zero: true,
};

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
    fn open(&self, id: &MemoryId, create: bool) -> Result<Option<Db>, MemoryError> {
        // A concurrent creator may publish the schema while this connection waits
        // for the write lock; Turso then fails the transaction closed, so retry.
        let mut attempts = 0;
        loop {
            match self.open_once(id, create) {
                Err(MemoryError::Sqlite(error)) if error.is_schema_changed() && attempts < 3 => {
                    attempts += 1;
                }
                result => return result,
            }
        }
    }
    fn open_once(&self, id: &MemoryId, create: bool) -> Result<Option<Db>, MemoryError> {
        let path = self.path(id);
        if create {
            std::fs::create_dir_all(&self.root)?;
        } else {
            match std::fs::symlink_metadata(&path) {
                // A zero-length file was created by a peer that has not yet
                // initialized the database; it reads as absent.
                Ok(metadata) if metadata.is_file() && metadata.len() == 0 => return Ok(None),
                Ok(_) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
                Err(error) => return Err(error.into()),
            }
        }
        // Never decide "new" from a filesystem probe: concurrent creators would
        // disagree with the database. The facade creates the file; the schema state
        // is decided below under the write lock.
        let _first_use = if create {
            crate::sql::first_use_guard(&path)
        } else {
            None
        };
        let mut conn =
            crate::sql::open_writable(&path, create, Duration::from_millis(5_000), STORE_VERSIONS)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version: i64 = tx
            .connection()
            .pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            9 => {}
            8 => changes::migrate_v8_to_v9(&tx)?,
            7 => {
                records::schema(&tx)?;
                history::migrate(&tx, id.as_str())?;
                changes::migrate_v8_to_v9(&tx)?;
            }
            0 if is_empty_database(tx.connection())? => {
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
        let entry_id = tx.connection().last_insert_rowid();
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
            let mut rows = statement.query(())?;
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
