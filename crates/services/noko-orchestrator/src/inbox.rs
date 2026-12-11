//! Durable, idempotent local command inbox.
use crate::ids::{DroneId, EscalationRequestId, InboxId, ProposalId, ThreadRef};
use noko_clock::Clock;
use noko_sqlitex::{Database, TransactionBehavior};
use noko_tasks::{TopicId, WorkItemId};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use uuid::Uuid;

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS inbox (id INTEGER PRIMARY KEY, idempotency_key TEXT NOT NULL UNIQUE, kind_json TEXT NOT NULL, status TEXT NOT NULL, host_id TEXT, claimed_at INTEGER, result_json TEXT, error TEXT, created_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS inbox_pending ON inbox(status,id);";

/// Target placement for a send request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Placement {
    Auto,
    Local,
    Node(String),
}
/// Instruction submitted by a client.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SendInstruction {
    pub text: String,
    pub topic: Option<TopicId>,
    pub workflow_hint: Option<String>,
    #[serde(default)]
    pub after: Vec<DroneId>,
    pub placement: Placement,
    pub detach: bool,
    pub cwd: Option<PathBuf>,
}
/// Answer payloads, including string payloads queued by earlier versions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum InboxAnswer {
    Typed(crate::state::EscalationAnswer),
    Legacy(String),
}
/// Commands accepted by the host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum InboxCommand {
    Send(SendInstruction),
    Research {
        question: String,
        topic: Option<TopicId>,
        thread: Option<ThreadRef>,
    },
    ResearchClose {
        thread: ThreadRef,
    },
    ResearchPromote {
        thread: ThreadRef,
        title: String,
    },
    Answer {
        drone: DroneId,
        request_id: EscalationRequestId,
        answer: InboxAnswer,
    },
    Cancel {
        drone: DroneId,
    },
    ContinueApproved {
        proposal: ProposalId,
    },
}
/// Current command state.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum InboxStatus {
    Pending,
    Claimed { host_id: Uuid, claimed_at: i64 },
    Done { result_json: serde_json::Value },
    Failed { error: String },
}
/// A durable command and its state.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InboxEntry {
    pub id: InboxId,
    pub idempotency_key: String,
    pub command: InboxCommand,
    pub status: InboxStatus,
    pub created_at: i64,
}
/// Inbox storage or command failure.
#[derive(Debug, thiserror::Error)]
pub enum InboxError {
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Database(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("invalid stored inbox entry: {0}")]
    Invalid(String),
    #[error("inbox lock poisoned")]
    Poisoned,
    #[error("inbox entry not found")]
    NotFound,
    #[error("command is not claimed by this host")]
    NotClaimed,
    #[error("timed out awaiting inbox result")]
    Timeout,
}
/// A connection to the persistent inbox.
pub struct Inbox {
    db: Mutex<Database>,
    clock: Arc<dyn Clock>,
}
impl Inbox {
    pub fn new(db: Database, clock: Arc<dyn Clock>) -> Result<Self, InboxError> {
        // Existing databases may have passed the formerly empty inbox migration.
        db.connection().execute_batch(MIGRATION_SQL)?;
        db.connection().execute_batch("CREATE TABLE IF NOT EXISTS autonomous_task_acceptance (item TEXT NOT NULL, epoch TEXT NOT NULL, inbox_id INTEGER NOT NULL UNIQUE REFERENCES inbox(id), drone_id TEXT NOT NULL, PRIMARY KEY(item,epoch))")?;
        Ok(Self {
            db: Mutex::new(db),
            clock,
        })
    }
    pub fn submit(&self, key: &str, command: &InboxCommand) -> Result<InboxId, InboxError> {
        if key.starts_with("autonomous-task:") {
            return Err(InboxError::Invalid("reserved idempotency key".into()));
        }
        if matches!(command, InboxCommand::Send(send) if send.after.len() > 8) {
            return Err(InboxError::Invalid(
                "at most eight dependencies are allowed".into(),
            ));
        }
        let json = serde_json::to_string(command)?;
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        db.connection().execute("INSERT INTO inbox(idempotency_key,kind_json,status,created_at) VALUES(?1,?2,'pending',?3) ON CONFLICT(idempotency_key) DO NOTHING", params![key,json,self.clock.now().timestamp_millis()])?;
        let id: i64 = db.connection().query_row(
            "SELECT id FROM inbox WHERE idempotency_key=?1",
            [key],
            |row| row.get(0),
        )?;
        id.try_into()
            .map_err(|e: crate::ids::InvalidId| InboxError::Invalid(e.to_string()))
    }
    /// Atomically accept a task dispatch and bind it to its preselected drone.
    /// Replays must carry exactly the same command and drone identity.
    pub fn accept_task_dispatch(
        &self,
        item: &WorkItemId,
        epoch: u64,
        drone: DroneId,
        command: &InboxCommand,
    ) -> Result<InboxId, InboxError> {
        self.accept_task_dispatch_inner(item, epoch, drone, command, None)
    }

    /// Atomically bind the reserved token limit to a durable task dispatch.
    /// The consumer must enforce this limit before executing the command.
    pub fn accept_budgeted_task_dispatch(
        &self,
        item: &WorkItemId,
        epoch: u64,
        drone: DroneId,
        command: &InboxCommand,
        token_limit: u64,
    ) -> Result<InboxId, InboxError> {
        if token_limit == 0 {
            return Err(InboxError::Invalid("token limit must be positive".into()));
        }
        self.accept_task_dispatch_inner(item, epoch, drone, command, Some(token_limit))
    }

    /// Retrieve the reservation belonging to a durable inbox command.
    pub fn task_dispatch_token_limit(&self, id: InboxId) -> Result<Option<u64>, InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        let value: Option<i64> = db
            .connection()
            .query_row(
                "SELECT token_limit FROM autonomous_dispatch_budget WHERE inbox_id=?1",
                [i64::from(id)],
                |row| row.get(0),
            )
            .optional()?;
        value
            .map(|value| {
                u64::try_from(value)
                    .map_err(|_| InboxError::Invalid("invalid stored token limit".into()))
            })
            .transpose()
    }

    fn accept_task_dispatch_inner(
        &self,
        item: &WorkItemId,
        epoch: u64,
        drone: DroneId,
        command: &InboxCommand,
        token_limit: Option<u64>,
    ) -> Result<InboxId, InboxError> {
        let token_limit = token_limit
            .map(|limit| {
                i64::try_from(limit).map_err(|_| {
                    InboxError::Invalid("token limit exceeds SQLite integer range".into())
                })
            })
            .transpose()?;
        if !matches!(command, InboxCommand::Send(send) if send.after.len() <= 8) {
            return Err(InboxError::Invalid("invalid task dispatch command".into()));
        }
        let key = format!("autonomous-task:{}:{epoch}", item.0);
        let json = serde_json::to_string(command)?;
        let mut db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let conn = tx.connection();
            let inserted = conn.execute("INSERT INTO inbox(idempotency_key,kind_json,status,created_at) VALUES(?1,?2,'pending',?3) ON CONFLICT(idempotency_key) DO NOTHING", params![key, json, self.clock.now().timestamp_millis()])?;
            let (id, stored): (i64, String) = conn.query_row(
                "SELECT id,kind_json FROM inbox WHERE idempotency_key=?1", [&key],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            if stored != json {
                return Err(InboxError::Invalid("task dispatch payload mismatch".into()));
            }
            if inserted == 1 && let Some(limit) = token_limit {
                conn.execute("INSERT INTO autonomous_dispatch_budget(inbox_id,token_limit) VALUES(?1,?2)", params![id, limit])?;
            }
            let stored_limit: Option<i64> = conn.query_row("SELECT token_limit FROM autonomous_dispatch_budget WHERE inbox_id=?1", [id], |row| row.get(0)).optional()?;
            if stored_limit != token_limit {
                return Err(InboxError::Invalid("task dispatch token limit mismatch".into()));
            }
            if inserted == 1 {
                conn.execute("INSERT INTO autonomous_task_acceptance(item,epoch,inbox_id,drone_id) VALUES(?1,?2,?3,?4)", params![item.0.to_string(), epoch.to_string(), id, drone.to_string()])?;
            }
            let accepted: Option<(i64, String)> = conn.query_row("SELECT inbox_id,drone_id FROM autonomous_task_acceptance WHERE item=?1 AND epoch=?2", params![item.0.to_string(), epoch.to_string()], |row| Ok((row.get(0)?, row.get(1)?))).optional()?;
            if accepted != Some((id, drone.to_string())) {
                return Err(InboxError::Invalid("task dispatch acceptance mismatch".into()));
            }
            conn.execute("INSERT INTO inbox_drone_dispatch(inbox_id,drone_id) VALUES(?1,?2) ON CONFLICT(inbox_id) DO NOTHING", params![id, drone.to_string()])?;
            let bound: String = conn.query_row("SELECT drone_id FROM inbox_drone_dispatch WHERE inbox_id=?1", [id], |row| row.get(0))?;
            if bound != drone.to_string() {
                return Err(InboxError::Invalid("task dispatch drone mismatch".into()));
            }
            id.try_into().map_err(|e: crate::ids::InvalidId| InboxError::Invalid(e.to_string()))
        })
    }

    /// Look up a durable task acceptance, rejecting an unexpected drone binding.
    pub fn task_dispatch_accepted(
        &self,
        item: &WorkItemId,
        epoch: u64,
        drone: DroneId,
    ) -> Result<bool, InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        let stored: Option<String> = db
            .connection()
            .query_row(
                "SELECT drone_id FROM autonomous_task_acceptance WHERE item=?1 AND epoch=?2",
                params![item.0.to_string(), epoch.to_string()],
                |row| row.get(0),
            )
            .optional()?;
        match stored {
            None => Ok(false),
            Some(id) if id == drone.to_string() => Ok(true),
            Some(_) => Err(InboxError::Invalid("task dispatch drone mismatch".into())),
        }
    }
    /// Persist a stable drone identity before any dispatch side effect.
    pub fn drone_for_dispatch(&self, id: InboxId) -> Result<DroneId, InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        let proposed = Uuid::now_v7().to_string();
        db.connection().execute(
            "INSERT INTO inbox_drone_dispatch(inbox_id,drone_id) VALUES(?1,?2) ON CONFLICT(inbox_id) DO NOTHING",
            params![i64::from(id), proposed],
        )?;
        let stored: String = db.connection().query_row(
            "SELECT drone_id FROM inbox_drone_dispatch WHERE inbox_id=?1",
            [i64::from(id)],
            |row| row.get(0),
        )?;
        stored
            .parse()
            .map_err(|e: crate::ids::InvalidId| InboxError::Invalid(e.to_string()))
    }
    pub fn get(&self, id: InboxId) -> Result<Option<InboxEntry>, InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        read_entry(db.connection(), i64::from(id))
    }
    pub fn claim_next(&self, host_id: Uuid) -> Result<Option<InboxEntry>, InboxError> {
        let mut db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let id: Option<i64> = tx.connection().query_row("SELECT id FROM inbox WHERE status='pending' ORDER BY id LIMIT 1", [], |r| r.get(0)).optional()?;
            if let Some(id) = id {
                tx.connection().execute("UPDATE inbox SET status='claimed',host_id=?1,claimed_at=?2 WHERE id=?3 AND status='pending'", params![host_id.to_string(), self.clock.now().timestamp_millis(), id])?;
                read_entry(tx.connection(), id)
            } else { Ok(None) }
        })
    }
    pub fn complete(
        &self,
        id: InboxId,
        host_id: Uuid,
        result: &serde_json::Value,
    ) -> Result<(), InboxError> {
        self.finish(
            id,
            host_id,
            "done",
            Some(serde_json::to_string(result)?),
            None,
        )
    }
    pub fn fail(&self, id: InboxId, host_id: Uuid, error: &str) -> Result<(), InboxError> {
        self.finish(id, host_id, "failed", None, Some(error))
    }
    fn finish(
        &self,
        id: InboxId,
        host_id: Uuid,
        status: &str,
        result: Option<String>,
        error: Option<&str>,
    ) -> Result<(), InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        let changed = db.connection().execute("UPDATE inbox SET status=?1,result_json=?2,error=?3 WHERE id=?4 AND status='claimed' AND host_id=?5", params![status,result,error,i64::from(id),host_id.to_string()])?;
        if changed == 0 {
            return Err(InboxError::NotClaimed);
        }
        Ok(())
    }
    /// Requeue claims belonging to a host whose lease no longer exists.
    /// The caller must hold the exclusive host lock while deciding which host is live.
    pub fn requeue_stale_claims(&self, active_host_id: Option<Uuid>) -> Result<usize, InboxError> {
        let db = self.db.lock().map_err(|_| InboxError::Poisoned)?;
        Ok(db.connection().execute("UPDATE inbox SET status='pending',host_id=NULL,claimed_at=NULL WHERE status='claimed' AND (?1 IS NULL OR host_id<>?1)", [active_host_id.map(|id| id.to_string())])?)
    }
    /// Poll until a command finishes or its deadline expires.
    pub async fn await_result(
        &self,
        id: InboxId,
        timeout: Duration,
    ) -> Result<InboxStatus, InboxError> {
        let deadline = Instant::now()
            .checked_add(timeout)
            .ok_or(InboxError::Timeout)?;
        let mut delay = Duration::from_millis(50);
        loop {
            let entry = self.get(id)?.ok_or(InboxError::NotFound)?;
            if matches!(
                entry.status,
                InboxStatus::Done { .. } | InboxStatus::Failed { .. }
            ) {
                return Ok(entry.status);
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(InboxError::Timeout);
            }
            tokio::time::sleep(delay.min(remaining)).await;
            delay = (delay * 2).min(Duration::from_millis(500));
        }
    }
}
fn read_entry(conn: &rusqlite::Connection, id: i64) -> Result<Option<InboxEntry>, InboxError> {
    type Row = (
        String,
        String,
        String,
        Option<String>,
        Option<i64>,
        Option<String>,
        Option<String>,
        i64,
    );
    let row: Option<Row> = conn.query_row("SELECT idempotency_key,kind_json,status,host_id,claimed_at,result_json,error,created_at FROM inbox WHERE id=?1", [id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,r.get(7)?))).optional()?;
    row.map(
        |(key, command, status, host, claimed, result, error, created)| {
            let invalid = || InboxError::Invalid("inconsistent state".into());
            let status = match status.as_str() {
                "pending" => InboxStatus::Pending,
                "claimed" => InboxStatus::Claimed {
                    host_id: Uuid::parse_str(&host.ok_or_else(invalid)?)
                        .map_err(|e| InboxError::Invalid(e.to_string()))?,
                    claimed_at: claimed.ok_or_else(invalid)?,
                },
                "done" => InboxStatus::Done {
                    result_json: serde_json::from_str(&result.ok_or_else(invalid)?)?,
                },
                "failed" => InboxStatus::Failed {
                    error: error.ok_or_else(invalid)?,
                },
                _ => return Err(invalid()),
            };
            Ok(InboxEntry {
                id: id
                    .try_into()
                    .map_err(|e: crate::ids::InvalidId| InboxError::Invalid(e.to_string()))?,
                idempotency_key: key,
                command: serde_json::from_str(&command)?,
                status,
                created_at: created,
            })
        },
    )
    .transpose()
}
