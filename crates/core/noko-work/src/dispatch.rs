//! Strictly read-only task preview and transaction-bound launch authorization.
use crate::{error::WorkStoreError, ids::TaskId, task::Task, workstore};
use chrono::{DateTime, Utc};
use noko_store_sqlite::Tx;
use rusqlite::OptionalExtension;
use std::path::{Path, PathBuf};

/// Read-only initialization of a local task execution.
///
/// This does not acquire locks or open the store for writing; callers may use
/// the resulting task to describe an execution without creating any files.
pub struct LocalExecutionPreview {
    task: Option<Task>,
}

impl LocalExecutionPreview {
    /// Initialize an execution preview using only the existing read-only store.
    pub fn initialize(root: impl Into<PathBuf>, task_id: &TaskId) -> Result<Self, WorkStoreError> {
        Ok(Self {
            task: TaskDispatcher::new(root).preview(task_id)?,
        })
    }

    /// Return the task resolved during initialization, if it exists.
    #[must_use]
    pub fn into_task(self) -> Option<Task> {
        self.task
    }
}

/// Dispatch operations against the unified runtime database root.
pub struct TaskDispatcher {
    root: PathBuf,
}

impl TaskDispatcher {
    /// Construct a dispatcher without touching the filesystem.
    #[must_use]
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// Runtime database root.
    #[must_use]
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Read an existing task without creating a database, schema, WAL or SHM.
    pub fn preview(&self, task_id: &TaskId) -> Result<Option<Task>, WorkStoreError> {
        let Some(db) = workstore::open_read_only(&self.root)? else {
            return Ok(None);
        };
        let connection = db.connection();
        let exists: bool = connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_tasks')", [], |row| row.get(0),
        ).map_err(backend)?;
        if !exists {
            return Ok(None);
        }
        let json: Option<String> = connection
            .query_row(
                "SELECT payload_json FROM work_tasks WHERE id=?1",
                [task_id.as_str()],
                |row| row.get(0),
            )
            .optional()
            .map_err(backend)?;
        json.map(|value| serde_json::from_str(&value).map_err(backend))
            .transpose()
    }

    /// Consume a launch token and issue a one-use lease credential in the caller's transaction.
    pub fn authorize(
        &self,
        tx: &Tx<'_>,
        session_id: &str,
        token: &[u8],
        credential: &[u8],
        now: DateTime<Utc>,
    ) -> Result<(), WorkStoreError> {
        workstore::launch::authorize_launch_issuing_lease_credential(
            tx, session_id, token, credential, now,
        )
    }
}

fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}
