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
#[derive(Clone, Debug)]
pub struct SearchQuery {
    pub text: String,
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
        let existing = match std::fs::symlink_metadata(&path) {
            Ok(_) => true,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
            Err(error) => return Err(error.into()),
        };
        if !existing && !create {
            return Ok(None);
        }
        if !existing {
            std::fs::create_dir_all(&self.root)?;
        }
        let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
        if !existing {
            flags |= OpenFlags::SQLITE_OPEN_CREATE;
        }
        let mut conn = Connection::open_with_flags(&path, flags)?;
        conn.busy_timeout(Duration::from_millis(5_000))?;
        let version: i64 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
        if existing && version != 7 && version != 8 {
            return Err(MemoryError::UnsupportedSchema(version));
        }
        conn.pragma_update(None, "foreign_keys", true)?;
        if !existing {
            conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
            conn.pragma_update(None, "journal_mode", "DELETE")?;
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            crate::schema::create(&tx)?;
            tx.commit()?;
        }
        if existing && version == 7 {
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let locked_version: i64 =
                tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
            match locked_version {
                7 => {
                    records::schema(&tx)?;
                    history::migrate(&tx, id.as_str())?;
                }
                8 => {}
                other => return Err(MemoryError::UnsupportedSchema(other)),
            }
            tx.commit()?;
        }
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
        let conn = self.open(id, true)?.ok_or(MemoryError::InvalidId)?;
        conn.execute(
            "INSERT INTO memory_entries(workflow_id,data) VALUES(?1,?2)",
            params![entry.workflow_id, serde_json::to_string(&entry.data)?],
        )?;
        Ok(conn.last_insert_rowid())
    }
    fn read_matching(
        &self,
        id: &MemoryId,
        workflow: Option<&str>,
        text: Option<&str>,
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
                if workflow.is_some_and(|filter| filter != workflow_id)
                    || text.is_some_and(|filter| !data.contains(filter))
                {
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
        for (entry_id, _) in &selected {
            tx.execute(
                "INSERT INTO memory_entry_references(entry_id,referenced_at) VALUES(?1,?2)",
                params![entry_id, now],
            )?;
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
        self.read_matching(id, query.workflow_id.as_deref(), None)
    }
    /// Load entries from all workflows and record references.
    pub fn load_all_workflows(&self, id: &MemoryId) -> Result<Vec<MemoryEntry>, MemoryError> {
        self.read_matching(id, None, None)
    }
    /// Search entries by literal serialized-data substring and record references.
    pub fn search(
        &self,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> Result<Vec<MemoryEntry>, MemoryError> {
        self.read_matching(id, None, Some(&query.text))
    }
}

/// Workflow-scoped durable record APIs.
pub mod records;

mod history;
pub use history::{RecordVersion, RetirementScope};

/// Atomic snapshot operations.
pub mod snapshot;

/// Durable scoped FIFO operations.
pub mod queue;
