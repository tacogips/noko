//! Durable, bounded delivery of redacted drone messages.
use noko_sqlitex::{Database, SqlitexError};
use rusqlite::{OptionalExtension, TransactionBehavior, params};

/// Default maximum number of queued messages per target.
pub const DEFAULT_MAX_SIZE: usize = 1024;
/// Default maximum delivery attempts.
pub const DEFAULT_MAX_ATTEMPTS: u32 = 20;

pub(crate) const MIGRATION_SQL: &str = "
CREATE TABLE IF NOT EXISTS outbox (
 target_env TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL,
 op TEXT NOT NULL, request_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 attempts INTEGER NOT NULL, max_attempts INTEGER NOT NULL,
 next_attempt_at INTEGER NOT NULL, created_at INTEGER NOT NULL,
 PRIMARY KEY(target_env, task_id, attempt_id, op, request_id)
);
CREATE TABLE IF NOT EXISTS sub_result_spill (
 target_env TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL,
 op TEXT NOT NULL, request_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 attempts INTEGER NOT NULL, max_attempts INTEGER NOT NULL,
 next_attempt_at INTEGER NOT NULL, created_at INTEGER NOT NULL,
 PRIMARY KEY(target_env, task_id, attempt_id, op, request_id)
);
CREATE TABLE IF NOT EXISTS dead_letters (
 target_env TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL,
 op TEXT NOT NULL, request_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 attempts INTEGER NOT NULL, max_attempts INTEGER NOT NULL,
 next_attempt_at INTEGER NOT NULL, created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS outbox_due ON outbox(target_env, next_attempt_at);
CREATE INDEX IF NOT EXISTS dead_letters_target ON dead_letters(target_env);
";

/// Durable operations; progress notifications are intentionally excluded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutboxOp {
    DroneCancel,
    DroneAnswer,
    DroneEscalate,
    DroneResult,
}
impl OutboxOp {
    fn as_str(self) -> &'static str {
        match self {
            Self::DroneCancel => "drone_cancel",
            Self::DroneAnswer => "drone_answer",
            Self::DroneEscalate => "drone_escalate",
            Self::DroneResult => "drone_result",
        }
    }
    fn parse(value: &str) -> rusqlite::Result<Self> {
        match value {
            "drone_cancel" => Ok(Self::DroneCancel),
            "drone_answer" => Ok(Self::DroneAnswer),
            "drone_escalate" => Ok(Self::DroneEscalate),
            "drone_result" => Ok(Self::DroneResult),
            _ => Err(rusqlite::Error::InvalidQuery),
        }
    }
}
/// The complete idempotency key. Use an empty request ID when none applies.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxKey {
    pub target_env: String,
    pub task_id: String,
    pub attempt_id: String,
    pub op: OutboxOp,
    pub request_id: String,
}
/// A persisted message; times are Unix milliseconds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub key: OutboxKey,
    pub payload_json: String,
    pub attempts: u32,
    pub max_attempts: u32,
    pub next_attempt_at: i64,
    pub created_at: i64,
}
impl Entry {
    /// Create an entry due at `now`, with the default maximum attempts.
    /// The caller must redact the payload before passing it here.
    pub fn new(key: OutboxKey, payload_json: String, now: i64) -> Self {
        Self {
            key,
            payload_json,
            attempts: 0,
            max_attempts: DEFAULT_MAX_ATTEMPTS,
            next_attempt_at: now,
            created_at: now,
        }
    }
}
/// The Lean enqueue outcome.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EnqueueOutcome {
    Enqueued,
    Duplicate,
    Full,
}
/// A bounded durable queue backed by the mesh database.
pub struct Outbox {
    db: Database,
    max_size: usize,
}
impl Outbox {
    /// Initialize the queue, including databases created before the outbox schema.
    pub fn new(mut db: Database, max_size: usize) -> Result<Self, SqlitexError> {
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.connection().execute_batch(MIGRATION_SQL)?;
            Ok::<_, SqlitexError>(())
        })?;
        Ok(Self { db, max_size })
    }
    /// Initialize with the default per-target capacity.
    pub fn with_defaults(db: Database) -> Result<Self, SqlitexError> {
        Self::new(db, DEFAULT_MAX_SIZE)
    }
    /// Enqueue a message. The caller must redact `payload_json` before calling this method.
    pub fn enqueue(&mut self, entry: &Entry) -> Result<EnqueueOutcome, SqlitexError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection(); let k = &entry.key;
            let exists: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5)", params![k.target_env,k.task_id,k.attempt_id,k.op.as_str(),k.request_id], |r| r.get(0))?;
            if exists { return Ok(EnqueueOutcome::Duplicate); }
            let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [&k.target_env], |r| r.get(0))?;
            if u64::try_from(count).unwrap_or(u64::MAX) >= u64::try_from(self.max_size).unwrap_or(u64::MAX) { return Ok(EnqueueOutcome::Full); }
            c.execute("INSERT INTO outbox VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)", params![k.target_env,k.task_id,k.attempt_id,k.op.as_str(),k.request_id,entry.payload_json,entry.attempts,entry.max_attempts,entry.next_attempt_at,entry.created_at])?;
            Ok(EnqueueOutcome::Enqueued)
        })
    }
    /// Move durable overflow results into available per-target queue capacity.
    pub fn promote_results(&mut self, target: &str) -> Result<usize, SqlitexError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [target], |r| r.get(0))?;
            let available = self.max_size.saturating_sub(usize::try_from(count).unwrap_or(usize::MAX));
            let limit = i64::try_from(available).unwrap_or(i64::MAX);
            let moved = c.execute("INSERT INTO outbox SELECT * FROM sub_result_spill WHERE rowid IN (SELECT rowid FROM sub_result_spill WHERE target_env=?1 ORDER BY rowid LIMIT ?2)", params![target, limit])?;
            c.execute("DELETE FROM sub_result_spill WHERE rowid IN (SELECT s.rowid FROM sub_result_spill s JOIN outbox o ON s.target_env=o.target_env AND s.task_id=o.task_id AND s.attempt_id=o.attempt_id AND s.op=o.op AND s.request_id=o.request_id WHERE s.target_env=?1)", [target])?;
            Ok(moved)
        })
    }
    /// Return entries eligible for delivery, ordered by due time and creation time.
    pub fn due(&self, target: &str, now: i64, limit: usize) -> Result<Vec<Entry>, SqlitexError> {
        let mut stmt = self.db.connection().prepare("SELECT * FROM outbox WHERE target_env=?1 AND next_attempt_at<=?2 ORDER BY next_attempt_at,created_at,rowid LIMIT ?3")?;
        let entries = stmt
            .query_map(
                params![target, now, i64::try_from(limit).unwrap_or(i64::MAX)],
                decode,
            )?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(entries)
    }
    /// Record a failed delivery and schedule the next attempt in milliseconds.
    pub fn record_retry(&mut self, key: &OutboxKey, now: i64) -> Result<bool, SqlitexError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c=tx.connection();
            let attempts: Option<u32> = c.query_row("SELECT attempts FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5", params![key.target_env,key.task_id,key.attempt_id,key.op.as_str(),key.request_id], |r| r.get(0)).optional()?;
            let Some(attempts) = attempts else { return Ok(false); };
            let delay = 1000_i64.saturating_mul(1_i64 << attempts.min(9)).min(300_000);
            c.execute("UPDATE outbox SET attempts=?6, next_attempt_at=?7 WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5", params![key.target_env,key.task_id,key.attempt_id,key.op.as_str(),key.request_id,attempts.saturating_add(1),now.saturating_add(delay)])?;
            Ok(true)
        })
    }
    /// Make queued messages eligible again after a new authenticated session.
    pub fn resume_target(&mut self, target: &str, now: i64) -> Result<(), SqlitexError> {
        self.db.connection().execute(
            "UPDATE outbox SET next_attempt_at=MIN(next_attempt_at, ?2) WHERE target_env=?1",
            params![target, now],
        )?;
        Ok(())
    }
    /// Remove an acknowledged key, returning whether it existed.
    pub fn ack(&mut self, key: &OutboxKey) -> Result<bool, SqlitexError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| Ok(tx.connection().execute("DELETE FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5", params![key.target_env,key.task_id,key.attempt_id,key.op.as_str(),key.request_id])? > 0))
    }
    /// Atomically move exhausted entries to dead letters.
    pub fn prune_dead_letters(&mut self) -> Result<Vec<Entry>, SqlitexError> {
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                let c = tx.connection();
                let entries = {
                    let mut stmt = c.prepare(
                        "SELECT * FROM outbox WHERE attempts >= max_attempts ORDER BY rowid",
                    )?;
                    stmt.query_map([], decode)?
                        .collect::<rusqlite::Result<Vec<_>>>()?
                };
                c.execute(
                    "INSERT INTO dead_letters SELECT * FROM outbox WHERE attempts >= max_attempts",
                    [],
                )?;
                c.execute("DELETE FROM outbox WHERE attempts >= max_attempts", [])?;
                Ok(entries)
            })
    }
    /// Count dead letters for one target.
    pub fn dead_letter_count(&self, target: &str) -> Result<u64, SqlitexError> {
        let count: i64 = self.db.connection().query_row(
            "SELECT COUNT(*) FROM dead_letters WHERE target_env=?1",
            [target],
            |r| r.get(0),
        )?;
        u64::try_from(count).map_err(|_| rusqlite::Error::IntegralValueOutOfRange(0, count).into())
    }
}
fn decode(row: &rusqlite::Row<'_>) -> rusqlite::Result<Entry> {
    let op: String = row.get(3)?;
    Ok(Entry {
        key: OutboxKey {
            target_env: row.get(0)?,
            task_id: row.get(1)?,
            attempt_id: row.get(2)?,
            op: OutboxOp::parse(&op)?,
            request_id: row.get(4)?,
        },
        payload_json: row.get(5)?,
        attempts: row.get(6)?,
        max_attempts: row.get(7)?,
        next_attempt_at: row.get(8)?,
        created_at: row.get(9)?,
    })
}
