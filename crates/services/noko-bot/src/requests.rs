//! Persistent, single-resolution questions and permissions.
use crate::ids::{BotId, RequestId};
use noko_sqlitex::{Database, SqlitexError, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE bot_requests (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, kind_json TEXT NOT NULL, status TEXT NOT NULL, option_id TEXT, correlation_id TEXT, expires_at INTEGER NOT NULL)";

/// A question or permission and its valid option identifiers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum RequestKind {
    /// A question for the user.
    Question {
        prompt: String,
        options: Vec<String>,
    },
    /// Permission to perform an action.
    Permission {
        action_summary: String,
        options: Vec<String>,
    },
}

impl RequestKind {
    fn options(&self) -> &[String] {
        match self {
            Self::Question { options, .. } | Self::Permission { options, .. } => options,
        }
    }
}

/// Request lifecycle state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RequestStatus {
    /// Awaiting a decision.
    Pending,
    /// A decision has been recorded.
    Resolved {
        option_id: String,
        correlation_id: String,
    },
    /// The deadline passed.
    Expired,
    /// The request was cancelled.
    Cancelled,
}

/// A persisted request. Times are UTC Unix milliseconds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    pub id: RequestId,
    pub bot_id: BotId,
    pub kind: RequestKind,
    pub status: RequestStatus,
    pub expires_at: i64,
}

/// Request persistence and resolution failures.
#[derive(Debug, thiserror::Error)]
pub enum RequestError {
    #[error(transparent)]
    Database(#[from] SqlitexError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("request is not pending")]
    NotPending,
    #[error("unknown request option")]
    UnknownOption,
    #[error("request has expired")]
    Expired,
    #[error("invalid request data in database")]
    InvalidData,
}

/// Synchronous request store. Run blocking calls off asynchronous executors.
pub struct SqliteRequestStore {
    db: Database,
}

impl SqliteRequestStore {
    /// Wrap an initialized bot database.
    pub fn new(db: Database) -> Self {
        Self { db }
    }

    /// Persist a pending request.
    pub fn open(
        &mut self,
        id: RequestId,
        bot_id: BotId,
        kind: RequestKind,
        expires_at: i64,
    ) -> Result<Request, RequestError> {
        let json = serde_json::to_string(&kind)?;
        self.db.connection().execute("INSERT INTO bot_requests (id, bot_id, kind_json, status, expires_at) VALUES (?1, ?2, ?3, 'pending', ?4)", params![id.to_string(), bot_id.to_string(), json, expires_at]).map_err(SqlitexError::from)?;
        Ok(Request {
            id,
            bot_id,
            kind,
            status: RequestStatus::Pending,
            expires_at,
        })
    }

    /// Read a request by identifier.
    pub fn get(&self, id: RequestId) -> Result<Option<Request>, RequestError> {
        let row = self.db.connection().query_row("SELECT bot_id, kind_json, status, option_id, correlation_id, expires_at FROM bot_requests WHERE id = ?1", [id.to_string()], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, Option<String>>(3)?, r.get::<_, Option<String>>(4)?, r.get::<_, i64>(5)?))).optional().map_err(SqlitexError::from)?;
        row.map(|(bot, kind, status, option, correlation, expires_at)| {
            let status = match status.as_str() {
                "pending" => RequestStatus::Pending,
                "resolved" => RequestStatus::Resolved {
                    option_id: option.ok_or(RequestError::InvalidData)?,
                    correlation_id: correlation.ok_or(RequestError::InvalidData)?,
                },
                "expired" => RequestStatus::Expired,
                "cancelled" => RequestStatus::Cancelled,
                _ => return Err(RequestError::InvalidData),
            };
            Ok(Request {
                id,
                bot_id: bot.parse().map_err(|_| RequestError::InvalidData)?,
                kind: serde_json::from_str(&kind)?,
                status,
                expires_at,
            })
        })
        .transpose()
    }

    /// Resolve atomically; see `BotPairingAuth.lean` theorems
    /// `checked_permission_only_resolves_once`, `permission_unknown_option_unchanged`,
    /// and `perm_single_resolution_and_job_idempotency`.
    pub fn resolve(
        &mut self,
        id: RequestId,
        option_id: &str,
        correlation_id: &str,
        now: i64,
    ) -> Result<(), RequestError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let row: Option<(String, String, i64)> = tx.connection().query_row("SELECT kind_json, status, expires_at FROM bot_requests WHERE id = ?1", [id.to_string()], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional().map_err(SqlitexError::from)?;
            let (kind, status, expires_at) = row.ok_or(RequestError::NotPending)?;
            if status != "pending" { return Err(RequestError::NotPending); }
            if now >= expires_at { return Err(RequestError::Expired); }
            let kind: RequestKind = serde_json::from_str(&kind)?;
            if !kind.options().iter().any(|option| option == option_id) { return Err(RequestError::UnknownOption); }
            tx.execute("UPDATE bot_requests SET status = 'resolved', option_id = ?2, correlation_id = ?3 WHERE id = ?1", params![id.to_string(), option_id, correlation_id])?;
            Ok(())
        })
    }

    /// Mark pending requests whose deadlines have passed as expired.
    pub fn expire_due(&mut self, now: i64) -> Result<usize, RequestError> {
        self.db.connection().execute("UPDATE bot_requests SET status = 'expired' WHERE status = 'pending' AND expires_at <= ?1", [now]).map_err(SqlitexError::from).map_err(RequestError::from)
    }
}
