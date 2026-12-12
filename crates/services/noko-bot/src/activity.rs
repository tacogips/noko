//! Bounded activity journal and deterministic session reducer.
use crate::ids::{BotId, EpochNo, EventSeq, RequestId};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_sqlitex::{Database, SqlitexError, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

/// Poll step while waiting for new events (milliseconds).
const POLL_STEP_MS: i64 = 50;

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE activity_sequences (bot_id TEXT PRIMARY KEY, seq INTEGER NOT NULL); CREATE TABLE activity_events (bot_id TEXT NOT NULL, seq INTEGER NOT NULL, epoch INTEGER NOT NULL, kind_json TEXT NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL, state_json TEXT NOT NULL, PRIMARY KEY(bot_id,seq)); CREATE INDEX activity_epoch ON activity_events(bot_id,epoch,seq); CREATE TABLE activity_tool_calls (bot_id TEXT NOT NULL, epoch INTEGER NOT NULL, call_id TEXT NOT NULL, terminal INTEGER NOT NULL, PRIMARY KEY(bot_id,epoch,call_id));";
/// Journal event type.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ActivityKind {
    UserMessage,
    BotMessage,
    NeedsYou,
    ToolCallStarted { call_id: String },
    ToolCallFinished { call_id: String, status: String },
    DroneDispatched { drone_id: String },
    DroneReceipt { drone_id: String, status: String },
    RequestOpened { request_id: RequestId },
    RequestResolved { request_id: RequestId },
}
/// A persisted activity event.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActivityEvent {
    pub seq: EventSeq,
    pub bot_id: BotId,
    pub epoch: EpochNo,
    pub kind: ActivityKind,
    pub text: String,
    pub at: i64,
}
/// Reduced tool call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolCall {
    pub call_id: String,
    pub status: String,
}
/// Bounded state derived from journal events.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionState {
    pub tool_calls: Vec<ToolCall>,
}
fn apply(state: &mut SessionState, kind: &ActivityKind) {
    let (id, status) = match kind {
        ActivityKind::ToolCallStarted { call_id } => (call_id, "running"),
        ActivityKind::ToolCallFinished { call_id, status } => (call_id, status.as_str()),
        _ => return,
    };
    let id = capped(id, 1024);
    let status = capped(status, 128);
    if let Some(index) = state.tool_calls.iter().position(|c| c.call_id == id) {
        let mut call = state.tool_calls.remove(index);
        if call.status == "running" && status != "running" {
            call.status = status;
        }
        state.tool_calls.push(call);
    } else {
        state.tool_calls.push(ToolCall {
            call_id: id,
            status,
        });
    }
    if state.tool_calls.len() > 200 {
        let index = state
            .tool_calls
            .iter()
            .position(|c| c.status != "running")
            .unwrap_or(0);
        state.tool_calls.remove(index);
    }
}
/// Reduce events in order while retaining recent calls and protecting terminal states.
#[must_use]
pub fn reduce(events: &[ActivityEvent]) -> SessionState {
    let mut state = SessionState::default();
    let mut terminal = HashSet::new();
    for event in events {
        match &event.kind {
            ActivityKind::ToolCallStarted { call_id } if terminal.contains(call_id) => continue,
            ActivityKind::ToolCallFinished { call_id, status }
                if status == "running" && terminal.contains(call_id) =>
            {
                continue;
            }
            ActivityKind::ToolCallFinished { call_id, status } if status != "running" => {
                terminal.insert(call_id.clone());
            }
            _ => {}
        }
        apply(&mut state, &event.kind);
    }
    state
}
fn capped(value: &str, max: usize) -> String {
    let mut end = value.len().min(max);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    value[..end].to_owned()
}
fn bounded_kind(kind: ActivityKind) -> ActivityKind {
    match kind {
        ActivityKind::ToolCallStarted { call_id } => ActivityKind::ToolCallStarted {
            call_id: capped(&call_id, 1024),
        },
        ActivityKind::ToolCallFinished { call_id, status } => ActivityKind::ToolCallFinished {
            call_id: capped(&call_id, 1024),
            status: capped(&status, 128),
        },
        ActivityKind::DroneDispatched { drone_id } => ActivityKind::DroneDispatched {
            drone_id: capped(&drone_id, 1024),
        },
        ActivityKind::DroneReceipt { drone_id, status } => ActivityKind::DroneReceipt {
            drone_id: capped(&drone_id, 1024),
            status: capped(&status, 128),
        },
        other => other,
    }
}
/// Query bounds are clamped on use.
#[derive(Debug, Clone)]
pub struct ActivityQuery {
    pub bot_id: BotId,
    pub after_sequence: i64,
    pub limit: Option<i64>,
    pub wait_ms: i64,
}
/// Activity persistence failures.
#[derive(Debug, thiserror::Error)]
pub enum ActivityError {
    #[error(transparent)]
    Database(#[from] SqlitexError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("invalid stored activity data")]
    InvalidData,
    #[error("activity database lock poisoned")]
    Lock,
    #[error("too many active tool calls")]
    TooManyActiveToolCalls,
}
/// Synchronous journal. Async callers should use `spawn_blocking`.
pub struct SqliteActivityStore {
    db: Mutex<Database>,
    clock: Arc<dyn Clock>,
    redactor: Redactor,
}
impl SqliteActivityStore {
    pub fn new(db: Database, clock: Arc<dyn Clock>, redactor: Redactor) -> Self {
        Self {
            db: Mutex::new(db),
            clock,
            redactor,
        }
    }
    pub fn append(
        &self,
        bot_id: BotId,
        epoch: EpochNo,
        kind: ActivityKind,
        text: &str,
    ) -> Result<ActivityEvent, ActivityError> {
        let text = capped(&self.redactor.redact_str(text), 8192);
        let kind = bounded_kind(kind);
        let kind_json = serde_json::to_string(&kind)?;
        let at = self.clock.now().timestamp_millis();
        let epoch_num = i64::try_from(u64::from(epoch)).map_err(|_| ActivityError::InvalidData)?;
        let mut db = self.db.lock().map_err(|_| ActivityError::Lock)?;
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.execute("INSERT INTO activity_sequences VALUES (?1,1) ON CONFLICT(bot_id) DO UPDATE SET seq=seq+1", [bot_id.to_string()])?;
            let seq: i64 = tx.connection().query_row("SELECT seq FROM activity_sequences WHERE bot_id=?1", [bot_id.to_string()], |r| r.get(0)).map_err(SqlitexError::from)?;
            let old: Option<String> = tx.connection().query_row("SELECT state_json FROM activity_states WHERE bot_id=?1 AND epoch=?2", params![bot_id.to_string(),epoch_num], |r| r.get(0)).optional().map_err(SqlitexError::from)?;
            let mut state: SessionState = old.map_or_else(|| Ok(SessionState::default()), |v| serde_json::from_str(&v))?;
            let terminal = match &kind {
                ActivityKind::ToolCallStarted { call_id } | ActivityKind::ToolCallFinished { call_id, status: _ } => {
                    tx.connection().query_row("SELECT terminal FROM activity_tool_calls WHERE bot_id=?1 AND epoch=?2 AND call_id=?3", params![bot_id.to_string(), epoch_num, call_id], |r| r.get::<_, bool>(0)).optional().map_err(SqlitexError::from)?.unwrap_or(false)
                }
                _ => false,
            };
            if !terminal || !match &kind { ActivityKind::ToolCallStarted { .. } => true, ActivityKind::ToolCallFinished { status, .. } => status == "running", _ => false } {
                apply(&mut state, &kind);
            }
            match &kind {
                ActivityKind::ToolCallStarted { call_id } => {
                    let existing: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM activity_tool_calls WHERE bot_id=?1 AND epoch=?2 AND call_id=?3)", params![bot_id.to_string(),epoch_num,call_id], |r| r.get(0)).map_err(SqlitexError::from)?;
                    let active: i64 = tx.connection().query_row("SELECT COUNT(*) FROM activity_tool_calls WHERE bot_id=?1 AND epoch=?2 AND terminal=0", params![bot_id.to_string(),epoch_num], |r| r.get(0)).map_err(SqlitexError::from)?;
                    if !existing && active >= 2000 { return Err(ActivityError::TooManyActiveToolCalls); }
                    tx.execute("INSERT OR IGNORE INTO activity_tool_calls VALUES (?1,?2,?3,0)", params![bot_id.to_string(),epoch_num,call_id])?;
                }
                ActivityKind::ToolCallFinished { call_id, status } if status != "running" => {
                    tx.execute("INSERT INTO activity_tool_calls VALUES (?1,?2,?3,1) ON CONFLICT(bot_id,epoch,call_id) DO UPDATE SET terminal=1", params![bot_id.to_string(),epoch_num,call_id])?;
                }
                _ => {}
            }
            let state = serde_json::to_string(&state)?;
            tx.execute("INSERT INTO activity_states VALUES (?1,?2,?3) ON CONFLICT(bot_id,epoch) DO UPDATE SET state_json=excluded.state_json", params![bot_id.to_string(),epoch_num,state])?;
            tx.execute("INSERT INTO activity_events VALUES (?1,?2,?3,?4,?5,?6)", params![bot_id.to_string(),seq,epoch_num,kind_json,text,at])?;
            tx.execute("DELETE FROM activity_events WHERE bot_id=?1 AND epoch=?2 AND seq NOT IN (SELECT seq FROM activity_events WHERE bot_id=?1 AND epoch=?2 ORDER BY seq DESC LIMIT 2000)", params![bot_id.to_string(),epoch_num])?;
            tx.execute("DELETE FROM activity_tool_calls WHERE rowid IN (SELECT rowid FROM activity_tool_calls WHERE bot_id=?1 AND epoch=?2 AND terminal=1 ORDER BY rowid ASC LIMIT MAX(0, (SELECT COUNT(*) FROM activity_tool_calls WHERE bot_id=?1 AND epoch=?2) - 2000))", params![bot_id.to_string(),epoch_num])?;
            Ok(ActivityEvent { seq: seq.try_into().map_err(|_| ActivityError::InvalidData)?, bot_id, epoch, kind, text, at })
        })
    }
    pub fn read(&self, query: ActivityQuery) -> Result<Vec<ActivityEvent>, ActivityError> {
        let after = query.after_sequence.max(0);
        let limit = query.limit.unwrap_or(200).clamp(1, 500);
        let wait = query.wait_ms.clamp(0, 25_000);
        let started = self.clock.now();
        let wall_started = Instant::now();
        let events = self.read_once(query.bot_id, after, limit)?;
        if self.poll_finished(&events, started, wait, wall_started) {
            return Ok(events);
        }
        let poll =
            || self.poll_until_ready(query.bot_id, after, limit, wait, started, wall_started);
        // A nested runtime cannot be driven on a runtime thread, so poll on a
        // separate thread when called from inside one.
        if tokio::runtime::Handle::try_current().is_ok() {
            std::thread::scope(|scope| {
                scope
                    .spawn(poll)
                    .join()
                    .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
            })
        } else {
            poll()
        }
    }
    fn poll_finished(
        &self,
        events: &[ActivityEvent],
        started: noko_clock::InstantUtc,
        wait: i64,
        wall_started: Instant,
    ) -> bool {
        !events.is_empty()
            || self
                .clock
                .now()
                .signed_duration_since(started)
                .num_milliseconds()
                >= wait
            || wall_started.elapsed() >= Duration::from_millis(u64::try_from(wait).unwrap_or(0))
    }
    /// Sleep in short steps and re-read until events arrive or the wait elapses.
    /// The helper runtime is built once per call rather than once per step.
    fn poll_until_ready(
        &self,
        bot_id: BotId,
        after: i64,
        limit: i64,
        wait: i64,
        started: noko_clock::InstantUtc,
        wall_started: Instant,
    ) -> Result<Vec<ActivityEvent>, ActivityError> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .ok();
        loop {
            let elapsed = self
                .clock
                .now()
                .signed_duration_since(started)
                .num_milliseconds()
                .max(0);
            let duration = Duration::from_millis(
                u64::try_from((wait - elapsed).min(POLL_STEP_MS)).unwrap_or(0),
            );
            match &runtime {
                Some(runtime) => runtime.block_on(async { self.clock.sleep(duration).await }),
                None => std::thread::sleep(duration),
            }
            let events = self.read_once(bot_id, after, limit)?;
            if self.poll_finished(&events, started, wait, wall_started) {
                return Ok(events);
            }
        }
    }
    fn read_once(
        &self,
        bot_id: BotId,
        after: i64,
        limit: i64,
    ) -> Result<Vec<ActivityEvent>, ActivityError> {
        let db = self.db.lock().map_err(|_| ActivityError::Lock)?;
        let mut stmt = db.connection().prepare_cached("SELECT seq,epoch,kind_json,text,at FROM activity_events WHERE bot_id=?1 AND seq>?2 ORDER BY seq LIMIT ?3").map_err(SqlitexError::from)?;
        let rows = stmt
            .query_map(params![bot_id.to_string(), after, limit], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            })
            .map_err(SqlitexError::from)?;
        rows.map(|r| {
            let (seq, epoch, kind, text, at) = r.map_err(SqlitexError::from)?;
            Ok(ActivityEvent {
                seq: seq.try_into().map_err(|_| ActivityError::InvalidData)?,
                bot_id,
                epoch: u64::try_from(epoch)
                    .map_err(|_| ActivityError::InvalidData)?
                    .try_into()
                    .map_err(|_| ActivityError::InvalidData)?,
                kind: serde_json::from_str(&kind)?,
                text,
                at,
            })
        })
        .collect()
    }
}
