//! Durable dispatch ledger and scheduled job safety policy.
use crate::ids::BotId;
use noko_sqlitex::Database;
use rusqlite::params;
use std::{path::PathBuf, sync::Mutex};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS bot_job_runs (bot_id TEXT NOT NULL, job TEXT NOT NULL, period_key TEXT NOT NULL, PRIMARY KEY(bot_id,job,period_key));";
/// Scheduled job kinds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JobKind {
    Upkeep,
    LookAround,
}
impl JobKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Upkeep => "upkeep",
            Self::LookAround => "look-around",
        }
    }
}
/// Job operation failure.
#[derive(Debug, thiserror::Error)]
pub enum JobError {
    #[error("database lock poisoned")]
    Lock,
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error("upkeep removes too many notes")]
    UpkeepRemovesTooMuch,
    #[error("look-around policy permits writes")]
    LookAroundWrites,
}
/// SQLite-backed, process-safe dispatch ledger.
pub struct SqliteJobLedger {
    db: Mutex<Database>,
}
impl SqliteJobLedger {
    #[must_use]
    pub fn new(db: Database) -> Self {
        Self { db: Mutex::new(db) }
    }
    /// Atomically claim a period. See `job_dispatch_records_and_prevents_repeat`.
    pub fn record_and_check(
        &self,
        bot: BotId,
        job: JobKind,
        period_key: &str,
    ) -> Result<bool, JobError> {
        let db = self.db.lock().map_err(|_| JobError::Lock)?;
        Ok(db.connection().execute(
            "INSERT OR IGNORE INTO bot_job_runs(bot_id,job,period_key) VALUES(?1,?2,?3)",
            params![bot.to_string(), job.as_str(), period_key],
        )? == 1)
    }
}
/// Select up to 30 oldest unrecorded periods, using lexically ordered period keys.
#[must_use]
pub fn catch_up_periods<'a>(
    periods: &'a [String],
    recorded: &std::collections::HashSet<String>,
) -> Vec<&'a str> {
    let mut result: Vec<_> = periods
        .iter()
        .filter(|p| !recorded.contains(*p))
        .map(String::as_str)
        .collect();
    result.sort_unstable();
    result.truncate(30);
    result
}
/// Validate an upkeep plan before applying it.
pub fn validate_upkeep(note_count: usize, removed: usize) -> Result<(), JobError> {
    if removed > note_count
        || (note_count > 0 && note_count <= 3 && removed == note_count)
        || (note_count >= 4 && removed > note_count / 2)
    {
        Err(JobError::UpkeepRemovesTooMuch)
    } else {
        Ok(())
    }
}
/// Static execution restrictions checked before a look-around is launched.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LookAroundPolicy {
    pub force_read_only_sandbox: bool,
    pub permission_wait_ms: u64,
    pub api_keys: Vec<String>,
    pub writable_paths: Vec<PathBuf>,
    pub mutating_commands: bool,
    pub mutating_plugins: bool,
}
impl Default for LookAroundPolicy {
    fn default() -> Self {
        Self {
            force_read_only_sandbox: true,
            permission_wait_ms: 0,
            api_keys: Vec::new(),
            writable_paths: Vec::new(),
            mutating_commands: false,
            mutating_plugins: false,
        }
    }
}
impl LookAroundPolicy {
    /// Reject unsafe workflows (`lookAround_rejects_writes`).
    pub fn validate(&self) -> Result<(), JobError> {
        if !self.force_read_only_sandbox
            || self.permission_wait_ms != 0
            || !self.api_keys.is_empty()
            || !self.writable_paths.is_empty()
            || self.mutating_commands
            || self.mutating_plugins
        {
            Err(JobError::LookAroundWrites)
        } else {
            Ok(())
        }
    }
}
