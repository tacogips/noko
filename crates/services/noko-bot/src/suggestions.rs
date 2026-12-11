//! Durable suggestions and their single-resolution lifecycle.
use crate::ids::{BotId, SuggestionId};
use noko_sqlitex::{Database, SqlitexError};
use rusqlite::{OptionalExtension, params};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS bot_suggestions (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, text TEXT NOT NULL, status TEXT NOT NULL CHECK(status IN ('open','accepted','started','dismissed')))";

/// The state of a suggestion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SuggestionStatus {
    /// Awaiting a decision.
    Open,
    /// Accepted but not started.
    Accepted,
    /// Work has started.
    Started,
    /// Declined.
    Dismissed,
}

impl SuggestionStatus {
    fn as_str(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Accepted => "accepted",
            Self::Started => "started",
            Self::Dismissed => "dismissed",
        }
    }
    fn parse(value: &str) -> Result<Self, SuggestionError> {
        match value {
            "open" => Ok(Self::Open),
            "accepted" => Ok(Self::Accepted),
            "started" => Ok(Self::Started),
            "dismissed" => Ok(Self::Dismissed),
            _ => Err(SuggestionError::InvalidData),
        }
    }
}

/// A persisted suggestion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Suggestion {
    pub id: SuggestionId,
    pub bot_id: BotId,
    pub text: String,
    pub status: SuggestionStatus,
}

/// Persistence or lifecycle failure.
#[derive(Debug, thiserror::Error)]
pub enum SuggestionError {
    #[error(transparent)]
    Database(#[from] SqlitexError),
    #[error("invalid suggestion transition")]
    SuggestionTransition,
    #[error("invalid suggestion data in database")]
    InvalidData,
}

/// SQLite-backed suggestion store.
pub struct SqliteSuggestionStore {
    db: Database,
}

impl SqliteSuggestionStore {
    /// Wrap an initialized bot database.
    pub fn new(db: Database) -> Self {
        Self { db }
    }

    /// Create an open suggestion.
    pub fn open(
        &mut self,
        id: SuggestionId,
        bot_id: BotId,
        text: &str,
    ) -> Result<Suggestion, SuggestionError> {
        self.db.connection().execute("INSERT INTO bot_suggestions (id, bot_id, text, status) VALUES (?1, ?2, ?3, 'open')", params![id.to_string(), bot_id.to_string(), text]).map_err(SqlitexError::from)?;
        Ok(Suggestion {
            id,
            bot_id,
            text: text.to_owned(),
            status: SuggestionStatus::Open,
        })
    }

    /// Read a suggestion by identifier.
    pub fn get(&self, id: SuggestionId) -> Result<Option<Suggestion>, SuggestionError> {
        let row = self
            .db
            .connection()
            .query_row(
                "SELECT bot_id, text, status FROM bot_suggestions WHERE id = ?1",
                [id.to_string()],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(SqlitexError::from)?;
        row.map(|(bot, text, status)| {
            Ok(Suggestion {
                id,
                bot_id: bot.parse().map_err(|_| SuggestionError::InvalidData)?,
                text,
                status: SuggestionStatus::parse(&status)?,
            })
        })
        .transpose()
    }

    /// Atomically advance from open to accepted or dismissed, or accepted to started.
    /// Every other transition, including a missing identifier, fails unchanged.
    pub fn decide(
        &mut self,
        id: SuggestionId,
        next: SuggestionStatus,
    ) -> Result<(), SuggestionError> {
        let previous = match next {
            SuggestionStatus::Accepted | SuggestionStatus::Dismissed => SuggestionStatus::Open,
            SuggestionStatus::Started => SuggestionStatus::Accepted,
            SuggestionStatus::Open => return Err(SuggestionError::SuggestionTransition),
        };
        let changed = self
            .db
            .connection()
            .execute(
                "UPDATE bot_suggestions SET status = ?2 WHERE id = ?1 AND status = ?3",
                params![id.to_string(), next.as_str(), previous.as_str()],
            )
            .map_err(SqlitexError::from)?;
        if changed == 1 {
            Ok(())
        } else {
            Err(SuggestionError::SuggestionTransition)
        }
    }
}
