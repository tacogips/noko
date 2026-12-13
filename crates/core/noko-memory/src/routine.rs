//! SQLite persistence for routine records.

use chrono::{DateTime, Utc};
use noko_routine::{RoutineRecord, record_run_completion, resolve_overlap};
use noko_sqlitex::turso::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A routine together with its optional event and binding metadata.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Routine {
    pub record: RoutineRecord,
    pub event_source: Option<Value>,
    pub binding: Option<Value>,
    pub completion_notes: Option<String>,
}

/// Failure to validate or persist a routine.
#[derive(Debug, thiserror::Error)]
pub enum RoutineError {
    #[error("routine fields must not be empty")]
    InvalidRecord,
    #[error("routine not found")]
    NotFound,
    #[error("invalid overlap: {0}")]
    InvalidOverlap(#[from] noko_routine::RoutineError),
    #[error("database error: {0}")]
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
    #[error("invalid routine data: {0}")]
    Json(#[from] serde_json::Error),
}

/// Routines persisted in a caller-owned SQLite database.
pub struct RoutineStore<'a> {
    conn: &'a mut Connection,
}
impl<'a> RoutineStore<'a> {
    /// Create the routine table on an already admitted database.
    pub fn new(conn: &'a mut Connection) -> Result<Self, RoutineError> {
        conn.execute_batch("CREATE TABLE IF NOT EXISTS routines (id TEXT PRIMARY KEY NOT NULL, data TEXT NOT NULL)")?;
        Ok(Self { conn })
    }
    fn validate(routine: &Routine) -> Result<(), RoutineError> {
        let record = &routine.record;
        if [
            &record.id,
            &record.name,
            &record.task,
            &record.schedule,
            &record.workflow,
        ]
        .iter()
        .any(|value| value.trim().is_empty())
        {
            return Err(RoutineError::InvalidRecord);
        }
        if let Some(overlap) = record.overlap.as_ref() {
            // Validate the complete supplied layer even if its policy is absent.
            let mut settings = overlap.clone();
            if settings.policy.is_none() {
                settings.policy = Some("skip".to_owned());
            }
            resolve_overlap(Some(&settings), None)?;
        }
        Ok(())
    }
    /// Validate before replacing a routine, leaving existing data untouched on error.
    pub fn save(&mut self, routine: &Routine) -> Result<(), RoutineError> {
        Self::validate(routine)?;
        let data = serde_json::to_string(routine)?;
        self.conn.execute("INSERT INTO routines(id,data) VALUES(?1,?2) ON CONFLICT(id) DO UPDATE SET data=excluded.data", params![routine.record.id, data])?;
        Ok(())
    }
    /// List routines in stable identifier order.
    pub fn list(&self) -> Result<Vec<Routine>, RoutineError> {
        let mut statement = self.conn.prepare("SELECT data FROM routines ORDER BY id")?;
        let rows = statement.query_map((), |row| row.get::<_, String>(0))?;
        let mut result = Vec::new();
        for row in rows {
            result.push(serde_json::from_str(&row?)?);
        }
        Ok(result)
    }
    /// Atomically advance a routine's completion count and last-run timestamp.
    pub fn record_run(
        &mut self,
        id: &str,
        completed_at: DateTime<Utc>,
    ) -> Result<(), RoutineError> {
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let data: Option<String> = tx
            .query_row(
                "SELECT data FROM routines WHERE id=?1",
                params![id],
                |row| row.get(0),
            )
            .optional()?;
        let mut routine: Routine = serde_json::from_str(&data.ok_or(RoutineError::NotFound)?)?;
        record_run_completion(&mut routine.record, completed_at);
        routine.record.updated_at = routine.record.updated_at.max(completed_at);
        Self::validate(&routine)?;
        tx.execute(
            "UPDATE routines SET data=?2 WHERE id=?1",
            params![id, serde_json::to_string(&routine)?],
        )?;
        tx.commit()?;
        Ok(())
    }
}
