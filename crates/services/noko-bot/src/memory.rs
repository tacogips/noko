//! Audited, partitioned bot memory with an unambiguous Markdown codec.
use crate::ids::MemoryPartition;
use noko_redact::Redactor;
use noko_sqlitex::{Database, SqlitexError, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS bot_memory (partition TEXT PRIMARY KEY, revision INTEGER NOT NULL, markdown TEXT NOT NULL); CREATE TABLE IF NOT EXISTS bot_memory_changes (partition TEXT NOT NULL, revision INTEGER NOT NULL, authority TEXT NOT NULL, before_markdown TEXT NOT NULL, after_markdown TEXT NOT NULL, PRIMARY KEY(partition, revision)); CREATE TABLE IF NOT EXISTS bot_memory_pending (partition TEXT PRIMARY KEY, expected_revision INTEGER NOT NULL, authority TEXT NOT NULL, markdown TEXT NOT NULL);";

const ENTRY_LIMIT: usize = 4_000;
const ENTRY_COUNT_LIMIT: usize = 500;
const PROMPT_LIMIT: usize = 16_000;
const HISTORY_LIMIT: usize = 50;
type EntryRanges = [Vec<std::ops::Range<usize>>; 4];

/// Source of a memory mutation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Authority {
    User,
    Correction,
    Upkeep,
    Review,
    External,
}

/// A uniquely identified memory entry. Text can contain arbitrary UTF-8 and newlines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemoryEntry {
    pub id: String,
    pub text: String,
}

/// The four sections of one memory partition.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BotMemory {
    pub instructions: Vec<MemoryEntry>,
    pub preferences: Vec<MemoryEntry>,
    pub notes: Vec<MemoryEntry>,
    pub history: Vec<MemoryEntry>,
}

/// Memory validation and persistence failures.
#[derive(Debug, thiserror::Error)]
pub enum MemoryError {
    #[error(transparent)]
    Database(#[from] SqlitexError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("invalid memory document")]
    InvalidDocument,
    #[error("memory limit exceeded")]
    Limit,
    #[error("instruction changes require user or correction authority")]
    Authority,
    #[error("memory revision is stale")]
    StaleRevision,
    #[error("a pending memory intent already exists")]
    PendingIntent,
}

impl BotMemory {
    fn sections(&self) -> [&Vec<MemoryEntry>; 4] {
        [
            &self.instructions,
            &self.preferences,
            &self.notes,
            &self.history,
        ]
    }
    fn validate(&self) -> Result<(), MemoryError> {
        let mut ids = HashSet::new();
        let mut count = 0;
        for entry in self.sections().into_iter().flatten() {
            count += 1;
            if entry.id.is_empty()
                || entry.id.len() > ENTRY_LIMIT
                || entry.text.len() > ENTRY_LIMIT
                || !ids.insert(&entry.id)
            {
                return Err(MemoryError::Limit);
            }
        }
        if count > ENTRY_COUNT_LIMIT || self.history.len() > HISTORY_LIMIT {
            return Err(MemoryError::Limit);
        }
        Ok(())
    }
    /// Encode as Markdown sections containing JSON-escaped entry records.
    pub fn encode(&self) -> Result<String, MemoryError> {
        self.encode_with_ranges().map(|(output, _)| output)
    }

    fn encode_with_ranges(&self) -> Result<(String, EntryRanges), MemoryError> {
        self.validate()?;
        let mut out = String::new();
        let mut ranges: EntryRanges = Default::default();
        for (index, (name, entries)) in ["Instructions", "Preferences", "Notes", "History"]
            .into_iter()
            .zip(self.sections())
            .enumerate()
        {
            out.push_str("## ");
            out.push_str(name);
            out.push('\n');
            for entry in entries {
                let start = out.len();
                out.push_str("- ");
                out.push_str(&serde_json::to_string(entry)?);
                out.push('\n');
                ranges[index].push(start..out.len());
            }
        }
        Ok((out, ranges))
    }
    /// Decode a document emitted by [`Self::encode`], rejecting malformed sections.
    pub fn decode(markdown: &str) -> Result<Self, MemoryError> {
        let mut result = Self::default();
        let mut section = None;
        let mut next = 0;
        for line in markdown.lines() {
            if let Some(header) = line.strip_prefix("## ") {
                let names = ["Instructions", "Preferences", "Notes", "History"];
                if names.get(next) != Some(&header) {
                    return Err(MemoryError::InvalidDocument);
                }
                section = Some(next);
                next += 1;
            } else {
                let value = line
                    .strip_prefix("- ")
                    .ok_or(MemoryError::InvalidDocument)?;
                let entry = serde_json::from_str(value)?;
                match section {
                    Some(0) => result.instructions.push(entry),
                    Some(1) => result.preferences.push(entry),
                    Some(2) => result.notes.push(entry),
                    Some(3) => result.history.push(entry),
                    _ => return Err(MemoryError::InvalidDocument),
                }
            }
        }
        if next != 4 {
            return Err(MemoryError::InvalidDocument);
        }
        result.validate()?;
        Ok(result)
    }
    fn redacted(&self, redactor: &Redactor) -> Self {
        let mut memory = self.clone();
        for entry in memory
            .instructions
            .iter_mut()
            .chain(&mut memory.preferences)
            .chain(&mut memory.notes)
            .chain(&mut memory.history)
        {
            entry.id = redactor.redact_str(&entry.id);
            entry.text = redactor.redact_str(&entry.text);
        }
        memory
    }
}

/// A stored revision, starting at zero for an empty partition.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryRevision {
    pub revision: u64,
    pub memory: BotMemory,
}
/// One durable change in a partition.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryChange {
    pub revision: u64,
    pub authority: Authority,
    pub before: BotMemory,
    pub after: BotMemory,
}
/// SQLite-backed memory, scoped by a validated memory partition.
pub struct SqliteMemoryStore {
    db: Database,
    redactor: Redactor,
}
impl SqliteMemoryStore {
    pub fn new(db: Database, redactor: Redactor) -> Self {
        Self { db, redactor }
    }
    pub fn load(&self, partition: &MemoryPartition) -> Result<MemoryRevision, MemoryError> {
        let row: Option<(i64, String)> = self
            .db
            .connection()
            .query_row(
                "SELECT revision, markdown FROM bot_memory WHERE partition=?1",
                [partition.to_string()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(SqlitexError::from)?;
        match row {
            Some((revision, markdown)) => Ok(MemoryRevision {
                revision: u64::try_from(revision).map_err(|_| MemoryError::InvalidDocument)?,
                memory: BotMemory::decode(&markdown)?,
            }),
            None => Ok(MemoryRevision {
                revision: 0,
                memory: BotMemory::default(),
            }),
        }
    }
    /// Replace memory if its revision still matches, recording the change atomically.
    pub fn save(
        &mut self,
        partition: &MemoryPartition,
        expected_revision: u64,
        authority: Authority,
        memory: &BotMemory,
    ) -> Result<u64, MemoryError> {
        let redacted = memory.redacted(&self.redactor);
        let after = redacted.encode()?;
        let expected = i64::try_from(expected_revision).map_err(|_| MemoryError::StaleRevision)?;
        let source = serde_json::to_string(&authority)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let row: Option<(i64, String)> = tx.connection().query_row("SELECT revision, markdown FROM bot_memory WHERE partition=?1", [partition.to_string()], |r| Ok((r.get(0)?, r.get(1)?))).optional().map_err(SqlitexError::from)?;
            let (revision, before) = match row { Some(row) => row, None => (0, BotMemory::default().encode()?) };
            if revision != expected { return Err(MemoryError::StaleRevision); }
            let old = BotMemory::decode(&before)?;
            if old.instructions != redacted.instructions && !matches!(authority, Authority::User | Authority::Correction) { return Err(MemoryError::Authority); }
            let next = revision.checked_add(1).ok_or(MemoryError::Limit)?;
            tx.execute("INSERT INTO bot_memory(partition,revision,markdown) VALUES(?1,?2,?3) ON CONFLICT(partition) DO UPDATE SET revision=excluded.revision,markdown=excluded.markdown", params![partition.to_string(), next, after])?;
            tx.execute("INSERT INTO bot_memory_changes VALUES(?1,?2,?3,?4,?5)", params![partition.to_string(),next,source,before,after])?;
            u64::try_from(next).map_err(|_| MemoryError::Limit)
        })
    }
    /// Persist an intent before coordinating a change with another durable store.
    pub fn stage_intent(
        &mut self,
        partition: &MemoryPartition,
        expected_revision: u64,
        authority: Authority,
        memory: &BotMemory,
    ) -> Result<(), MemoryError> {
        let markdown = memory.redacted(&self.redactor).encode()?;
        let expected = i64::try_from(expected_revision).map_err(|_| MemoryError::StaleRevision)?;
        let source = serde_json::to_string(&authority)?;
        let inserted = self
            .db
            .connection()
            .execute(
                "INSERT OR IGNORE INTO bot_memory_pending VALUES(?1,?2,?3,?4)",
                params![partition.to_string(), expected, source, markdown],
            )
            .map_err(SqlitexError::from)?;
        if inserted == 0 {
            return Err(MemoryError::PendingIntent);
        }
        Ok(())
    }
    /// Reconcile an intent after a successful external operation. Repeating after a crash is safe.
    pub fn reconcile_intent(&mut self, partition: &MemoryPartition) -> Result<bool, MemoryError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let row: Option<(i64,String,String)> = tx.connection().query_row("SELECT expected_revision,authority,markdown FROM bot_memory_pending WHERE partition=?1", [partition.to_string()], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional().map_err(SqlitexError::from)?;
            let Some((expected, source, after)) = row else { return Ok::<_, MemoryError>(Ok(false)); };
            let current: Option<(i64,String)> = tx.connection().query_row("SELECT revision,markdown FROM bot_memory WHERE partition=?1", [partition.to_string()], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(SqlitexError::from)?;
            let (revision, before) = match current { Some(row) => row, None => (0, BotMemory::default().encode()?) };
            if revision != expected {
                tx.execute("DELETE FROM bot_memory_pending WHERE partition=?1", [partition.to_string()])?;
                return Ok(Err(MemoryError::StaleRevision));
            }
            let authority: Authority = serde_json::from_str(&source)?;
            let old = BotMemory::decode(&before)?;
            let new = BotMemory::decode(&after)?;
            if old.instructions != new.instructions && !matches!(authority, Authority::User | Authority::Correction) {
                tx.execute("DELETE FROM bot_memory_pending WHERE partition=?1", [partition.to_string()])?;
                return Ok(Err(MemoryError::Authority));
            }
            let next = revision.checked_add(1).ok_or(MemoryError::Limit)?;
            tx.execute("INSERT INTO bot_memory(partition,revision,markdown) VALUES(?1,?2,?3) ON CONFLICT(partition) DO UPDATE SET revision=excluded.revision,markdown=excluded.markdown", params![partition.to_string(),next,after])?;
            tx.execute("INSERT INTO bot_memory_changes VALUES(?1,?2,?3,?4,?5)", params![partition.to_string(),next,source,before,after])?;
            tx.execute("DELETE FROM bot_memory_pending WHERE partition=?1", [partition.to_string()])?;
            Ok(Ok(true))
        })?
    }
    /// Return durable changes in revision order.
    pub fn history(&self, partition: &MemoryPartition) -> Result<Vec<MemoryChange>, MemoryError> {
        let mut statement = self.db.connection().prepare("SELECT revision, authority, before_markdown, after_markdown FROM bot_memory_changes WHERE partition=?1 ORDER BY revision").map_err(SqlitexError::from)?;
        let rows = statement
            .query_map([partition.to_string()], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                ))
            })
            .map_err(SqlitexError::from)?;
        let mut changes = Vec::new();
        for row in rows {
            let (revision, authority, before, after) = row.map_err(SqlitexError::from)?;
            changes.push(MemoryChange {
                revision: u64::try_from(revision).map_err(|_| MemoryError::InvalidDocument)?,
                authority: serde_json::from_str(&authority)?,
                before: BotMemory::decode(&before)?,
                after: BotMemory::decode(&after)?,
            });
        }
        Ok(changes)
    }
    /// Render a redacted, UTF-8-safe bounded prompt block.
    pub fn render_prompt(&self, partition: &MemoryPartition) -> Result<String, MemoryError> {
        let memory = self.load(partition)?.memory.redacted(&self.redactor);
        let (mut prompt, ranges) = memory.encode_with_ranges()?;
        for section in ranges.iter().rev() {
            if prompt.len() <= PROMPT_LIMIT {
                break;
            }
            let mut end = None;
            let mut size = prompt.len();
            for entry in section {
                if size <= PROMPT_LIMIT {
                    break;
                }
                size -= entry.len();
                end = Some(entry.end);
            }
            if let (Some(first), Some(end)) = (section.first(), end) {
                prompt.replace_range(first.start..end, "");
            }
        }
        Ok(prompt)
    }
}
