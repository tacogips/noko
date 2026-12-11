//! Atomic, bounded bot session epochs.
use crate::ids::{BotId, EpochNo};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_sqlitex::{Database, SqlitexError, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::sync::Arc;

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE bot_session_epochs (bot_id TEXT NOT NULL, epoch INTEGER NOT NULL, opened_at INTEGER NOT NULL, closed_at INTEGER, reason TEXT NOT NULL, handover_digest TEXT NOT NULL, active_receipts_json TEXT NOT NULL, PRIMARY KEY(bot_id, epoch)); CREATE UNIQUE INDEX bot_one_open_epoch ON bot_session_epochs(bot_id) WHERE closed_at IS NULL;";

/// Reason for opening an epoch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum EpochReason {
    Initial,
    ContextBudget,
    HostRestart,
    Manual,
}
/// Persistent session context. Timestamps are UTC milliseconds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BotSessionEpoch {
    pub bot_id: BotId,
    pub epoch: EpochNo,
    pub opened_at: i64,
    pub closed_at: Option<i64>,
    pub reason: EpochReason,
    pub handover_digest: String,
    pub active_receipts_json: String,
}
/// Epoch persistence failures.
#[derive(Debug, thiserror::Error)]
pub enum EpochError {
    #[error(transparent)]
    Database(#[from] SqlitexError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("invalid epoch data")]
    InvalidData,
    #[error("receipts must be an array")]
    InvalidReceipts,
}
/// Blocking SQLite epoch store.
pub struct SqliteEpochStore {
    db: Database,
    clock: Arc<dyn Clock>,
    redactor: Redactor,
}
impl SqliteEpochStore {
    pub fn new(db: Database, clock: Arc<dyn Clock>, redactor: Redactor) -> Self {
        Self {
            db,
            clock,
            redactor,
        }
    }
    pub fn current(&self, bot_id: BotId) -> Result<Option<BotSessionEpoch>, EpochError> {
        let value: Option<(i64,i64,Option<i64>,String,String,String)> = self.db.connection().query_row("SELECT epoch, opened_at, closed_at, reason, handover_digest, active_receipts_json FROM bot_session_epochs WHERE bot_id=?1 AND closed_at IS NULL", [bot_id.to_string()], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?))).optional().map_err(SqlitexError::from)?;
        value
            .map(
                |(epoch, opened_at, closed_at, reason, handover_digest, active_receipts_json)| {
                    Ok(BotSessionEpoch {
                        bot_id,
                        epoch: u64::try_from(epoch)
                            .map_err(|_| EpochError::InvalidData)?
                            .try_into()
                            .map_err(|_| EpochError::InvalidData)?,
                        opened_at,
                        closed_at,
                        reason: serde_json::from_str(&reason)?,
                        handover_digest,
                        active_receipts_json,
                    })
                },
            )
            .transpose()
    }
    pub fn rotate(
        &mut self,
        bot_id: BotId,
        reason: EpochReason,
        handover_digest: &str,
        receipts_json: &str,
    ) -> Result<BotSessionEpoch, EpochError> {
        let mut receipts: serde_json::Value = serde_json::from_str(receipts_json)?;
        receipts
            .as_array_mut()
            .ok_or(EpochError::InvalidReceipts)?
            .truncate(64);
        let receipts = serde_json::to_string(&receipts)?;
        let mut digest = self.redactor.redact_str(handover_digest);
        if digest.len() > 16_384 {
            let mut end = 16_384;
            while !digest.is_char_boundary(end) {
                end -= 1;
            }
            digest.truncate(end);
        }
        let now = self.clock.now().timestamp_millis();
        let reason_json = serde_json::to_string(&reason)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let last: Option<i64> = tx.connection().query_row("SELECT MAX(epoch) FROM bot_session_epochs WHERE bot_id=?1", [bot_id.to_string()], |r| r.get(0)).map_err(SqlitexError::from)?;
            let next = match last { Some(n) => n.checked_add(1).ok_or(EpochError::InvalidData)?, None => 0 };
            tx.execute("UPDATE bot_session_epochs SET closed_at=?2 WHERE bot_id=?1 AND closed_at IS NULL", params![bot_id.to_string(), now])?;
            tx.execute("INSERT INTO bot_session_epochs VALUES (?1,?2,?3,NULL,?4,?5,?6)", params![bot_id.to_string(),next,now,reason_json,digest,receipts])?;
            Ok(BotSessionEpoch { bot_id, epoch: u64::try_from(next).map_err(|_| EpochError::InvalidData)?.try_into().map_err(|_| EpochError::InvalidData)?, opened_at: now, closed_at: None, reason, handover_digest: digest, active_receipts_json: receipts })
        })
    }
}
/// Whether usage has reached three quarters of the context window.
#[must_use]
pub fn should_rotate(used_tokens: u64, window_tokens: u64) -> bool {
    window_tokens > 0 && u128::from(used_tokens) * 4 >= u128::from(window_tokens) * 3
}
