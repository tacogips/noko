//! Synchronous persistence for the single durable MainBot identity (D38).
use std::sync::{Arc, Mutex};

use noko_clock::Clock;
use noko_sqlitex::{Database, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::ids::{BotId, BotKind};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE bots (id TEXT PRIMARY KEY, kind TEXT NOT NULL UNIQUE, slug TEXT NOT NULL, persona_name TEXT NOT NULL, paused INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL)";

/// Bot persistence failures.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    /// Slug has no valid characters.
    #[error("invalid slug")]
    InvalidSlug,
    /// The bot has pending work in its open session.
    #[error("bot has running sessions")]
    RunningSessions,
    /// The bot does not exist.
    #[error("bot not found")]
    NotFound,
    /// Stored data is invalid.
    #[error("invalid stored bot data")]
    InvalidData,
    /// The database lock is poisoned.
    #[error("database lock poisoned")]
    Lock,
    /// SQLite operation failed.
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    /// Database transaction failed.
    #[error(transparent)]
    Database(#[from] noko_sqlitex::SqlitexError),
}

/// Durable bot identity and configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BotRecord {
    pub id: BotId,
    pub kind: BotKind,
    pub slug: String,
    pub persona_name: String,
    pub paused: bool,
    /// Unix milliseconds.
    pub created_at: i64,
}

/// Blocking bot persistence. Async callers should use `spawn_blocking`.
pub trait BotStore: Send + Sync {
    fn ensure_bot(&self, kind: BotKind, slug: &str) -> Result<BotRecord, StoreError>;
    fn get(&self, id: BotId) -> Result<Option<BotRecord>, StoreError>;
    fn get_by_kind(&self, kind: BotKind) -> Result<Option<BotRecord>, StoreError>;
    fn set_paused(&self, id: BotId, paused: bool) -> Result<(), StoreError>;
    fn delete(&self, id: BotId, force: bool) -> Result<(), StoreError>;
}

/// SQLite implementation backed by an initialized database.
pub struct SqliteBotStore {
    db: Mutex<Database>,
    clock: Arc<dyn Clock>,
}
impl SqliteBotStore {
    pub fn new(db: Database, clock: Arc<dyn Clock>) -> Self {
        Self {
            db: Mutex::new(db),
            clock,
        }
    }
}

/// Normalize a user-provided bot slug to ASCII and at most 63 bytes.
pub fn normalize_slug(input: &str) -> Result<String, StoreError> {
    let mut value = String::new();
    for c in input.to_lowercase().chars() {
        let mapped = if c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' {
            c
        } else {
            '-'
        };
        if mapped != '-' || !value.ends_with('-') {
            value.push(mapped);
        }
    }
    value.truncate(value.len().min(63));
    let value = value.trim_matches('-').to_owned();
    if value.is_empty() {
        Err(StoreError::InvalidSlug)
    } else {
        Ok(value)
    }
}

fn row(row: &rusqlite::Row<'_>) -> rusqlite::Result<(String, String, String, String, bool, i64)> {
    Ok((
        row.get(0)?,
        row.get(1)?,
        row.get(2)?,
        row.get(3)?,
        row.get(4)?,
        row.get(5)?,
    ))
}
fn record(value: (String, String, String, String, bool, i64)) -> Result<BotRecord, StoreError> {
    Ok(BotRecord {
        id: value.0.parse().map_err(|_| StoreError::InvalidData)?,
        kind: value.1.parse().map_err(|_| StoreError::InvalidData)?,
        slug: value.2,
        persona_name: value.3,
        paused: value.4,
        created_at: value.5,
    })
}
const SELECT: &str = "SELECT id,kind,slug,persona_name,paused,created_at FROM bots";
impl BotStore for SqliteBotStore {
    fn ensure_bot(&self, kind: BotKind, slug: &str) -> Result<BotRecord, StoreError> {
        let slug = normalize_slug(slug)?;
        let mut db = self.db.lock().map_err(|_| StoreError::Lock)?;
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let kind = kind.to_string();
            let id = uuid::Uuid::now_v7().to_string();
            let now = self.clock.now().timestamp_millis();
            tx.execute("INSERT OR IGNORE INTO bots(id,kind,slug,persona_name,paused,created_at) VALUES (?1,?2,?3,?3,0,?4)", params![id,kind,slug,now])?;
            let value = tx.connection().query_row(&format!("{SELECT} WHERE kind=?1"), [&kind], row)?;
            record(value)
        })
    }
    fn get(&self, id: BotId) -> Result<Option<BotRecord>, StoreError> {
        let db = self.db.lock().map_err(|_| StoreError::Lock)?;
        db.connection()
            .query_row(&format!("{SELECT} WHERE id=?1"), [id.to_string()], row)
            .optional()?
            .map(record)
            .transpose()
    }
    fn get_by_kind(&self, kind: BotKind) -> Result<Option<BotRecord>, StoreError> {
        let db = self.db.lock().map_err(|_| StoreError::Lock)?;
        db.connection()
            .query_row(&format!("{SELECT} WHERE kind=?1"), [kind.to_string()], row)
            .optional()?
            .map(record)
            .transpose()
    }
    fn set_paused(&self, id: BotId, paused: bool) -> Result<(), StoreError> {
        let db = self.db.lock().map_err(|_| StoreError::Lock)?;
        if db.connection().execute(
            "UPDATE bots SET paused=?1 WHERE id=?2",
            params![paused, id.to_string()],
        )? == 0
        {
            return Err(StoreError::NotFound);
        }
        Ok(())
    }
    fn delete(&self, id: BotId, force: bool) -> Result<(), StoreError> {
        let mut db = self.db.lock().map_err(|_| StoreError::Lock)?;
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let id = id.to_string();
            if !force {
                let running: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM bot_session_epochs e WHERE e.bot_id=?1 AND e.closed_at IS NULL AND (EXISTS(SELECT 1 FROM bot_requests r WHERE r.bot_id=e.bot_id AND r.status='pending') OR EXISTS(SELECT 1 FROM activity_tool_calls t WHERE t.bot_id=e.bot_id AND t.epoch=e.epoch AND t.terminal=0)))", [&id], |r| r.get(0))?;
                if running { return Err(StoreError::RunningSessions); }
            }
            if tx.execute("DELETE FROM bots WHERE id=?1", [&id])? == 0 { return Err(StoreError::NotFound); }
            Ok(())
        })
    }
}
