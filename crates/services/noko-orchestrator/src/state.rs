//! Durable drone lifecycle and escalation state.
use crate::{
    caps::{LaunchDigest, ResolvedLaunchPlan, WorkflowOrigin},
    ids::{AttemptId, DroneId, EscalationRequestId, OutputRefId},
};
use noko_sqlitex::{Database, TransactionBehavior};
use noko_tasks::TopicId;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{path::PathBuf, sync::Arc};

pub(crate) const MIGRATION_SQL: &str = "
CREATE TABLE drones (id TEXT PRIMARY KEY, record_json TEXT NOT NULL);
CREATE TABLE drone_events (id INTEGER PRIMARY KEY, drone TEXT NOT NULL, attempt INTEGER NOT NULL, event_json TEXT NOT NULL);
CREATE TABLE escalations (drone TEXT NOT NULL, attempt INTEGER NOT NULL, request_id TEXT NOT NULL, record_json TEXT NOT NULL, PRIMARY KEY(drone, attempt, request_id));";

/// Explicit authorization to retry a terminal attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryAuthorization {
    /// The caller has authorized a retry.
    Authorized,
    /// The caller has not authorized a retry.
    Denied,
}
/// Lifecycle states mirrored from the formal model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DroneState {
    Queued,
    Starting,
    Running,
    Stalled,
    WaitingUser,
    Disconnected,
    Cancelling,
    Completed,
    FailedStalled,
    FailedError,
    Cancelled,
}
impl DroneState {
    /// Whether the attempt has reached an absorbing state.
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Completed | Self::FailedStalled | Self::FailedError | Self::Cancelled
        )
    }
}
/// Watchdog usage and limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct WatchdogBudget {
    pub nudges_used: u64,
    pub max_nudges: u64,
    pub restarts_used: u64,
    pub max_restarts: u64,
}
/// Lifecycle input mirrored from the formal model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum DroneEvent {
    Placed,
    /// Local launch was handed to the executor.
    LaunchStarted,
    /// The remote node acknowledged the delegation.
    DelegationAccepted,
    FirstProgress,
    StallDetected,
    StallRecovered,
    WatchdogTick(WatchdogBudget),
    EscalationOpened,
    EscalationAnswered,
    NodeLost,
    NodeReconnected,
    CancelRequested,
    CancelTeardownConfirmed,
    CompleteOk,
    FailError,
    /// Local execution was interrupted by a host restart.
    HostRestart,
    /// Remote node could not be reached before the grace period expired.
    FailNodeLost,
}
/// Apply the Lean lifecycle transition, preserving its match order.
pub fn step_drone(s: DroneState, ev: &DroneEvent) -> DroneState {
    use DroneEvent as E;
    use DroneState as S;
    if s.is_terminal() {
        return s;
    }
    match (s, ev) {
        (S::Queued, E::Placed) => S::Starting,
        (S::Starting, E::FirstProgress) => S::Running,
        (S::Running, E::StallDetected) => S::Stalled,
        (S::Stalled, E::StallRecovered) => S::Running,
        (S::Stalled, E::WatchdogTick(w)) => {
            if w.nudges_used >= w.max_nudges && w.restarts_used >= w.max_restarts {
                S::FailedStalled
            } else {
                S::Stalled
            }
        }
        (S::Running, E::EscalationOpened) => S::WaitingUser,
        (S::WaitingUser, E::EscalationAnswered) => S::Running,
        (S::WaitingUser | S::Running | S::Stalled, E::NodeLost) => S::Disconnected,
        (S::Disconnected, E::NodeReconnected) => S::Running,
        (S::Running, E::CompleteOk) => S::Completed,
        (_, E::CancelRequested) => S::Cancelling,
        (S::Cancelling, E::CancelTeardownConfirmed) => S::Cancelled,
        (_, E::FailError | E::HostRestart | E::FailNodeLost) => S::FailedError,
        (state, _) => state,
    }
}
/// Executor placement for an attempt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Placement {
    Local,
    Remote { env_id: String },
}
/// Worktree metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeInfo {
    pub path: PathBuf,
    pub branch: String,
    pub base_commit: String,
}
/// Durable drone metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DroneRecord {
    pub id: DroneId,
    pub topic: TopicId,
    pub attempt: AttemptId,
    pub state: DroneState,
    pub placement: Placement,
    pub origin: WorkflowOrigin,
    pub launch_digest: LaunchDigest,
    pub output_ref: Option<OutputRefId>,
    pub followups: Vec<DroneId>,
    pub worktree: Option<WorktreeInfo>,
    pub created_at: String,
    pub updated_at: String,
}
/// Optional filters applied when listing drones.
#[derive(Debug, Default, Clone)]
pub struct DroneFilter {
    pub topic: Option<TopicId>,
    pub states: Vec<DroneState>,
}
/// An answer to an escalation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum EscalationAnswer {
    OptionId(String),
    Text(String),
}
/// Escalation details.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum EscalationKind {
    Question {
        prompt: String,
        options: Vec<String>,
    },
    Permission {
        action_summary: String,
    },
    StallExhausted,
    HardTimeout,
    QuotaExhausted {
        vendor: String,
    },
    NodeDisconnected {
        node: String,
    },
}
/// Escalation resolution status.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum EscalationStatus {
    Pending,
    Answered { answer: EscalationAnswer },
    Cancelled,
}
/// A request and its current resolution.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EscalationRecord {
    pub drone: DroneId,
    pub attempt: AttemptId,
    pub request_id: EscalationRequestId,
    pub kind: EscalationKind,
    pub status: EscalationStatus,
}
/// Durable store errors.
#[derive(Debug, thiserror::Error)]
pub enum StateError {
    #[error(transparent)]
    Database(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("drone not found")]
    NotFound,
    #[error("new attempt requires authorization and a terminal state")]
    RetryDenied,
    #[error("attempt counter exhausted")]
    AttemptExhausted,
}
/// Synchronous store. SQLite immediate transactions serialize competing updates.
pub struct DroneStore {
    db: Database,
    clock: Arc<dyn noko_clock::Clock>,
    redactor: noko_redact::Redactor,
}
impl DroneStore {
    pub fn new(
        db: Database,
        clock: Arc<dyn noko_clock::Clock>,
        redactor: noko_redact::Redactor,
    ) -> Self {
        Self {
            db,
            clock,
            redactor,
        }
    }
    pub fn create(&self, record: &DroneRecord) -> Result<(), StateError> {
        self.db.connection().execute(
            "INSERT INTO drones(id, record_json) VALUES (?1, ?2)",
            params![record.id.to_string(), serde_json::to_string(record)?],
        )?;
        Ok(())
    }
    /// Atomically persist a new attempt and its recovery plan.
    pub fn create_with_plan(
        &mut self,
        record: &DroneRecord,
        plan: &ResolvedLaunchPlan,
        deadline: i64,
    ) -> Result<(), StateError> {
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                tx.connection().execute(
                    "INSERT INTO drones(id, record_json) VALUES (?1, ?2)",
                    params![record.id.to_string(), serde_json::to_string(record)?],
                )?;
                tx.connection().execute(
                    "INSERT OR REPLACE INTO drone_launch_plans(drone, plan_json, deadline_unix_ms) VALUES (?1, ?2, ?3)",
                    params![plan.drone_id.to_string(), serde_json::to_string(plan)?, deadline],
                )?;
                Ok(())
            })
    }
    /// Save the launch plan used for recovery, including the original deadline.
    pub fn save_launch_plan(
        &self,
        plan: &ResolvedLaunchPlan,
        deadline: i64,
    ) -> Result<(), StateError> {
        self.db.connection().execute(
            "INSERT OR REPLACE INTO drone_launch_plans(drone, plan_json, deadline_unix_ms) VALUES (?1, ?2, ?3)",
            params![plan.drone_id.to_string(), serde_json::to_string(plan)?, deadline],
        )?;
        Ok(())
    }
    /// Load the original deadline for a persisted attempt.
    pub fn launch_deadline(&self, id: DroneId) -> Result<Option<i64>, StateError> {
        Ok(self
            .db
            .connection()
            .query_row(
                "SELECT deadline_unix_ms FROM drone_launch_plans WHERE drone=?1",
                [id.to_string()],
                |row| row.get(0),
            )
            .optional()?)
    }
    /// Load the plan and deadline saved for the current attempt.
    pub fn launch_plan(
        &self,
        id: DroneId,
    ) -> Result<Option<(ResolvedLaunchPlan, i64)>, StateError> {
        let row: Option<(String, i64)> = self
            .db
            .connection()
            .query_row(
                "SELECT plan_json, deadline_unix_ms FROM drone_launch_plans WHERE drone=?1",
                [id.to_string()],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        row.map(|(json, deadline)| Ok((serde_json::from_str(&json)?, deadline)))
            .transpose()
    }
    /// Whether this attempt was handed to the local executor.
    pub fn launch_started(&self, id: DroneId, attempt: AttemptId) -> Result<bool, StateError> {
        Ok(self.db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM drone_events WHERE drone=?1 AND attempt=?2 AND event_json=?3)",
            params![id.to_string(), u64::from(attempt).to_string(), serde_json::to_string(&DroneEvent::LaunchStarted)?],
            |row| row.get(0),
        )?)
    }
    /// Whether the remote node acknowledged this attempt.
    pub fn delegation_accepted(&self, id: DroneId, attempt: AttemptId) -> Result<bool, StateError> {
        Ok(self.db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM drone_events WHERE drone=?1 AND attempt=?2 AND event_json=?3)",
            params![id.to_string(), u64::from(attempt).to_string(), serde_json::to_string(&DroneEvent::DelegationAccepted)?],
            |row| row.get(0),
        )?)
    }
    /// Whether remote delivery was left unresolved when this attempt failed.
    pub fn node_lost(&self, id: DroneId, attempt: AttemptId) -> Result<bool, StateError> {
        Ok(self.db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM drone_events WHERE drone=?1 AND attempt=?2 AND failure_reason='NodeLost')",
            params![id.to_string(), u64::from(attempt).to_string()], |row| row.get(0),
        )?)
    }
    pub fn get(&self, id: DroneId) -> Result<Option<DroneRecord>, StateError> {
        read_record(self.db.connection(), id)
    }
    pub fn list(&self, filter: &DroneFilter) -> Result<Vec<DroneRecord>, StateError> {
        let mut stmt = self
            .db
            .connection()
            .prepare("SELECT record_json FROM drones ORDER BY id")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        let mut out = Vec::new();
        for row in rows {
            let rec: DroneRecord = serde_json::from_str(&row?)?;
            if filter.topic.as_ref().is_none_or(|t| *t == rec.topic)
                && (filter.states.is_empty() || filter.states.contains(&rec.state))
            {
                out.push(rec);
            }
        }
        Ok(out)
    }
    pub fn apply_event(
        &mut self,
        id: DroneId,
        attempt: AttemptId,
        event: &DroneEvent,
    ) -> Result<Option<DroneRecord>, StateError> {
        let now = self.clock.now().to_rfc3339();
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                let Some(mut rec) = read_record(tx.connection(), id)? else {
                    return Err(StateError::NotFound);
                };
                if rec.attempt != attempt {
                    return Ok(None);
                }
                rec.state = step_drone(rec.state, event);
                rec.updated_at = now;
                tx.connection().execute(
                    "INSERT INTO drone_events(drone, attempt, event_json, failure_reason) VALUES (?1, ?2, ?3, ?4)",
                    params![
                        id.to_string(),
                        u64::from(attempt).to_string(),
                        serde_json::to_string(event)?,
                        match event { DroneEvent::HostRestart => Some("HostRestart"), DroneEvent::FailNodeLost => Some("NodeLost"), _ => None },
                    ],
                )?;
                save_record(tx.connection(), &rec)?;
                Ok(Some(rec))
            })
    }
    /// Start a new attempt only when explicitly authorized and the old attempt is terminal.
    pub fn new_attempt(
        &mut self,
        id: DroneId,
        authorized: RetryAuthorization,
    ) -> Result<DroneRecord, StateError> {
        let now = self.clock.now().to_rfc3339();
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                let mut rec = read_record(tx.connection(), id)?.ok_or(StateError::NotFound)?;
                if authorized != RetryAuthorization::Authorized || !rec.state.is_terminal() {
                    return Err(StateError::RetryDenied);
                }
                rec.attempt = u64::from(rec.attempt)
                    .checked_add(1)
                    .and_then(|x| AttemptId::try_from(x).ok())
                    .ok_or(StateError::AttemptExhausted)?;
                rec.state = DroneState::Queued;
                rec.output_ref = None;
                rec.updated_at = now;
                save_record(tx.connection(), &rec)?;
                Ok(rec)
            })
    }
    /// Create a retry and replace its recovery plan in one transaction.
    pub fn new_attempt_with_plan(
        &mut self,
        plan: &mut ResolvedLaunchPlan,
        deadline: i64,
    ) -> Result<DroneRecord, StateError> {
        let now = self.clock.now().to_rfc3339();
        let rec = self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let mut rec = read_record(tx.connection(), plan.drone_id)?.ok_or(StateError::NotFound)?;
            if !rec.state.is_terminal() { return Err(StateError::RetryDenied); }
            rec.attempt = u64::from(rec.attempt).checked_add(1)
                .and_then(|x| AttemptId::try_from(x).ok()).ok_or(StateError::AttemptExhausted)?;
            rec.state = DroneState::Queued;
            rec.output_ref = None;
            rec.updated_at = now;
            let mut next_plan = plan.clone();
            next_plan.attempt = rec.attempt;
            save_record(tx.connection(), &rec)?;
            tx.connection().execute(
                "INSERT OR REPLACE INTO drone_launch_plans(drone, plan_json, deadline_unix_ms) VALUES (?1, ?2, ?3)",
                params![rec.id.to_string(), serde_json::to_string(&next_plan)?, deadline],
            )?;
            Ok(rec)
        })?;
        plan.attempt = rec.attempt;
        Ok(rec)
    }
    pub fn create_escalation(&self, record: &EscalationRecord) -> Result<(), StateError> {
        let mut rec = record.clone();
        match &mut rec.kind {
            EscalationKind::Question { prompt, options } => {
                *prompt = self.redactor.redact_str(prompt);
                for option in options {
                    *option = self.redactor.redact_str(option);
                }
            }
            EscalationKind::Permission { action_summary } => {
                *action_summary = self.redactor.redact_str(action_summary)
            }
            _ => {}
        }
        self.db.connection().execute(
            "INSERT INTO escalations(drone,attempt,request_id,record_json) VALUES (?1,?2,?3,?4)",
            params![
                rec.drone.to_string(),
                u64::from(rec.attempt).to_string(),
                rec.request_id.to_string(),
                serde_json::to_string(&rec)?
            ],
        )?;
        Ok(())
    }
    pub fn get_escalation(
        &self,
        drone: DroneId,
        attempt: AttemptId,
        request_id: &EscalationRequestId,
    ) -> Result<Option<EscalationRecord>, StateError> {
        read_escalation(self.db.connection(), drone, attempt, request_id)
    }
    pub fn resolve_escalation(
        &mut self,
        drone: DroneId,
        attempt: AttemptId,
        request_id: &EscalationRequestId,
        answer: EscalationAnswer,
    ) -> Result<Option<EscalationRecord>, StateError> {
        let answer = match answer {
            EscalationAnswer::Text(text) => EscalationAnswer::Text(self.redactor.redact_str(&text)),
            other => other,
        };
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let Some(mut rec) = read_escalation(tx.connection(), drone, attempt, request_id)? else {
                return Ok(None);
            };
            if rec.status != EscalationStatus::Pending {
                return Ok(None);
            }
            rec.status = EscalationStatus::Answered { answer };
            tx.connection().execute(
                "UPDATE escalations SET record_json=?4 WHERE drone=?1 AND attempt=?2 AND request_id=?3",
                params![drone.to_string(), u64::from(attempt).to_string(), request_id.to_string(), serde_json::to_string(&rec)?],
            )?;
            Ok(Some(rec))
        })
    }
}
fn read_record(db: &rusqlite::Connection, id: DroneId) -> Result<Option<DroneRecord>, StateError> {
    let json: Option<String> = db
        .query_row(
            "SELECT record_json FROM drones WHERE id=?1",
            [id.to_string()],
            |r| r.get(0),
        )
        .optional()?;
    json.map(|s| serde_json::from_str(&s).map_err(StateError::from))
        .transpose()
}
fn save_record(db: &rusqlite::Connection, rec: &DroneRecord) -> Result<(), StateError> {
    db.execute(
        "UPDATE drones SET record_json=?2 WHERE id=?1",
        params![rec.id.to_string(), serde_json::to_string(rec)?],
    )?;
    Ok(())
}
fn read_escalation(
    db: &rusqlite::Connection,
    drone: DroneId,
    attempt: AttemptId,
    request_id: &EscalationRequestId,
) -> Result<Option<EscalationRecord>, StateError> {
    let json: Option<String> = db
        .query_row(
            "SELECT record_json FROM escalations WHERE drone=?1 AND attempt=?2 AND request_id=?3",
            params![
                drone.to_string(),
                u64::from(attempt).to_string(),
                request_id.to_string()
            ],
            |r| r.get(0),
        )
        .optional()?;
    json.map(|s| serde_json::from_str(&s).map_err(StateError::from))
        .transpose()
}
