use std::sync::{Arc, Mutex};

use noko_clock::Clock;
use noko_knowledge::NoteId;
use noko_redact::Redactor;
use noko_sqlitex::Database;
use noko_tasks::TopicId;
use rusqlite::{OptionalExtension, params};

use crate::ids::{DroneId, ThreadRef};

/// A thread's lifecycle state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThreadStatus {
    Open,
    Closed,
    Failed,
}

/// A persisted research conversation.
#[derive(Debug, Clone)]
pub struct ResearchThread {
    pub thread_ref: ThreadRef,
    pub topic: TopicId,
    pub status: ThreadStatus,
    pub created_at: String,
    pub closed_at: Option<String>,
    pub chat_log_note: Option<NoteId>,
}

/// Participant or output reference recorded in a conversation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnRole {
    User,
    Bot,
    DroneRef,
}
impl TurnRole {
    fn as_str(self) -> &'static str {
        match self {
            Self::User => "User",
            Self::Bot => "Bot",
            Self::DroneRef => "DroneRef",
        }
    }
    fn parse(value: &str) -> Result<Self, ThreadError> {
        match value {
            "User" => Ok(Self::User),
            "Bot" => Ok(Self::Bot),
            "DroneRef" => Ok(Self::DroneRef),
            _ => Err(ThreadError::InvalidData),
        }
    }
}

/// A redacted persisted conversation entry.
#[derive(Debug, Clone)]
pub struct ResearchTurnRecord {
    pub thread_ref: ThreadRef,
    pub seq: u64,
    pub role: TurnRole,
    pub text: String,
    pub cited_doc_keys: Vec<String>,
    pub drone_id: Option<DroneId>,
}

#[derive(Debug, thiserror::Error)]
pub enum ThreadError {
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Knowledge(#[from] noko_knowledge::KnowledgeError),
    #[error("research thread not found")]
    NotFound,
    #[error("research thread is closed or archived")]
    NotWritable,
    #[error("turn exceeds 64 KiB")]
    TooLarge,
    #[error("invalid research thread data")]
    InvalidData,
    #[error("research thread database lock poisoned")]
    Poisoned,
}

/// Thread storage with explicit redaction and serialized sequence allocation.
pub struct ResearchThreadStore {
    db: Mutex<Database>,
    clock: Arc<dyn Clock>,
    redactor: Redactor,
}
impl ResearchThreadStore {
    /// Initialize tables even on databases that passed the previously empty migration.
    pub fn new(
        db: Database,
        clock: Arc<dyn Clock>,
        redactor: Redactor,
    ) -> Result<Self, ThreadError> {
        db.connection().execute_batch(super::MIGRATION_SQL)?;
        Ok(Self {
            db: Mutex::new(db),
            clock,
            redactor,
        })
    }
    /// Create an empty open thread under a topic.
    pub fn create(&self, topic: &TopicId) -> Result<ThreadRef, ThreadError> {
        let id = ThreadRef::try_from(uuid::Uuid::now_v7()).map_err(|_| ThreadError::InvalidData)?;
        let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        db.connection().execute("INSERT INTO research_threads(thread_ref,topic,status,created_at) VALUES(?1,?2,'Open',?3)", params![id.to_string(), topic.as_str(), self.clock.now().to_rfc3339()])?;
        Ok(id)
    }
    pub(crate) fn handoff_for_dispatch(
        &self,
        dispatch: DroneId,
    ) -> Result<Option<ThreadRef>, ThreadError> {
        let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let value: Option<String> = db
            .connection()
            .query_row(
                "SELECT thread_ref FROM research_handoffs WHERE dispatch_id=?1",
                [dispatch.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        value
            .map(|v| v.parse().map_err(|_| ThreadError::InvalidData))
            .transpose()
    }

    pub(crate) fn create_handoff(
        &self,
        dispatch: DroneId,
        topic: &TopicId,
        question: &str,
    ) -> Result<ThreadRef, ThreadError> {
        let text = self.redactor.redact_str(question);
        if text.len() > 64 * 1024 {
            return Err(ThreadError::TooLarge);
        }
        let id = ThreadRef::try_from(uuid::Uuid::now_v7()).map_err(|_| ThreadError::InvalidData)?;
        let mut db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing: Option<String> = tx
            .query_row(
                "SELECT thread_ref FROM research_handoffs WHERE dispatch_id=?1",
                [dispatch.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(existing) = existing {
            return existing.parse().map_err(|_| ThreadError::InvalidData);
        }
        tx.execute("INSERT INTO research_threads(thread_ref,topic,status,created_at) VALUES(?1,?2,'Open',?3)", params![id.to_string(), topic.as_str(), self.clock.now().to_rfc3339()])?;
        tx.execute(
            "INSERT INTO research_turns VALUES(?1,1,'User',?2,'[]',NULL)",
            params![id.to_string(), text],
        )?;
        tx.execute(
            "INSERT INTO research_handoffs VALUES(?1,?2)",
            params![dispatch.to_string(), id.to_string()],
        )?;
        tx.commit()?;
        Ok(id)
    }
    /// Record a failed newly-created research conversation and its output references.
    pub(crate) fn mark_failed(&self, id: ThreadRef) -> Result<(), ThreadError> {
        let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        db.connection().execute(
            "INSERT OR IGNORE INTO research_thread_failures(thread_ref) VALUES(?1)",
            [id.to_string()],
        )?;
        Ok(())
    }
    /// Retrieve a conversation's metadata.
    pub fn get(&self, id: ThreadRef) -> Result<Option<ResearchThread>, ThreadError> {
        let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let row = db.connection().query_row("SELECT topic,CASE WHEN EXISTS(SELECT 1 FROM research_thread_failures f WHERE f.thread_ref=research_threads.thread_ref) THEN 'Failed' ELSE status END,created_at,closed_at,chat_log_note FROM research_threads WHERE thread_ref=?1", [id.to_string()], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,Option<String>>(3)?,r.get::<_,Option<String>>(4)?))).optional()?;
        row.map(|(topic, status, created_at, closed_at, note)| {
            Ok(ResearchThread {
                thread_ref: id,
                topic: topic.parse().map_err(|_| ThreadError::InvalidData)?,
                status: match status.as_str() {
                    "Open" => ThreadStatus::Open,
                    "Closed" => ThreadStatus::Closed,
                    "Failed" => ThreadStatus::Failed,
                    _ => return Err(ThreadError::InvalidData),
                },
                created_at,
                closed_at,
                chat_log_note: note
                    .map(|n| {
                        uuid::Uuid::parse_str(&n)
                            .map(NoteId)
                            .map_err(|_| ThreadError::InvalidData)
                    })
                    .transpose()?,
            })
        })
        .transpose()
    }
    /// Append an entry after redaction, refusing oversized entries and archived threads.
    pub fn append(
        &self,
        id: ThreadRef,
        role: TurnRole,
        text: &str,
        citations: &[String],
        drone: Option<DroneId>,
    ) -> Result<u64, ThreadError> {
        let text = self.redactor.redact_str(text);
        if text.len() > 64 * 1024 {
            return Err(ThreadError::TooLarge);
        }
        let citations = serde_json::to_string(
            &citations
                .iter()
                .map(|value| self.redactor.redact_str(value))
                .collect::<Vec<_>>(),
        )?;
        if role == TurnRole::DroneRef
            && (drone.is_none() || text.parse::<crate::ids::OutputRefId>().is_err())
        {
            return Err(ThreadError::InvalidData);
        }
        let mut db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let status: Option<(String, Option<String>)> = tx
            .query_row(
                "SELECT CASE WHEN EXISTS(SELECT 1 FROM research_thread_failures f WHERE f.thread_ref=research_threads.thread_ref) THEN 'Failed' ELSE status END,chat_log_note FROM research_threads WHERE thread_ref=?1",
                [id.to_string()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match status {
            None => return Err(ThreadError::NotFound),
            Some((s, n)) if s != "Open" || n.is_some() => return Err(ThreadError::NotWritable),
            _ => {}
        }
        let seq: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq),0)+1 FROM research_turns WHERE thread_ref=?1",
            [id.to_string()],
            |r| r.get(0),
        )?;
        tx.execute(
            "INSERT INTO research_turns VALUES(?1,?2,?3,?4,?5,?6)",
            params![
                id.to_string(),
                seq,
                role.as_str(),
                text,
                citations,
                drone.map(|d| d.to_string())
            ],
        )?;
        tx.commit()?;
        u64::try_from(seq).map_err(|_| ThreadError::InvalidData)
    }
    /// Read entries in order.
    pub fn turns(&self, id: ThreadRef) -> Result<Vec<ResearchTurnRecord>, ThreadError> {
        let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let mut stmt = db.connection().prepare("SELECT seq,role,text,cited_doc_keys_json,drone_id FROM research_turns WHERE thread_ref=?1 ORDER BY seq")?;
        let rows = stmt.query_map([id.to_string()], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, Option<String>>(4)?,
            ))
        })?;
        let mut result = Vec::new();
        for row in rows {
            let (seq, role, text, citations, drone) = row?;
            result.push(ResearchTurnRecord {
                thread_ref: id,
                seq: u64::try_from(seq).map_err(|_| ThreadError::InvalidData)?,
                role: TurnRole::parse(&role)?,
                text,
                cited_doc_keys: serde_json::from_str(&citations)?,
                drone_id: drone
                    .map(|d| d.parse().map_err(|_| ThreadError::InvalidData))
                    .transpose()?,
            });
        }
        Ok(result)
    }
}

/// Callback invoked when a thread transitions to closed.
pub trait ThreadClosedHook: Send + Sync {
    fn thread_closed(&self, thread: ThreadRef, note: NoteId);
    /// Whether the hook records its own asynchronous outcome.
    fn records_outcome(&self) -> bool {
        false
    }
}

impl ResearchThreadStore {
    /// Archive the current conversation as an immutable knowledge chat log.
    pub fn archive_chat_log(
        &self,
        id: ThreadRef,
        knowledge: &dyn noko_knowledge::KnowledgeStore,
    ) -> Result<NoteId, ThreadError> {
        let mut db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let row: Option<(String, Option<String>)> = tx
            .query_row(
                "SELECT topic,chat_log_note FROM research_threads WHERE thread_ref=?1",
                [id.to_string()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let (topic, existing) = row.ok_or(ThreadError::NotFound)?;
        if let Some(note) = existing {
            return uuid::Uuid::parse_str(&note)
                .map(NoteId)
                .map_err(|_| ThreadError::InvalidData);
        }
        let (transcript, artifacts) = {
            let mut stmt = tx.prepare(
                "SELECT role,text,drone_id FROM research_turns WHERE thread_ref=?1 ORDER BY seq",
            )?;
            let rows = stmt.query_map([id.to_string()], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            })?;
            let mut transcript = Vec::new();
            let mut artifacts = Vec::new();
            for row in rows {
                let (role, text, drone) = row?;
                transcript.push(format!("{role}: {text}"));
                if role == "DroneRef" && drone.is_some() {
                    artifacts.push(text.clone());
                }
            }
            (transcript, artifacts)
        };
        let note = knowledge
            .archive_chat_log(noko_knowledge::ChatLogArchive {
                library: "research".into(),
                notebook: "chat-log".into(),
                thread_ref: id.to_string(),
                topic: Some(topic),
                transcript,
                linked_artifact_refs: artifacts,
            })
            .map_err(ThreadError::Knowledge)?;
        tx.execute(
            "UPDATE research_threads SET chat_log_note=?1 WHERE thread_ref=?2",
            params![note.0.to_string(), id.to_string()],
        )?;
        tx.commit()?;
        Ok(note)
    }
    /// Archive and close once, notifying the registered hook after the state transition.
    pub fn close(
        &self,
        id: ThreadRef,
        knowledge: &dyn noko_knowledge::KnowledgeStore,
        hook: &dyn ThreadClosedHook,
    ) -> Result<NoteId, ThreadError> {
        let note = self.archive_chat_log(id, knowledge)?;
        let mut db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let changed = tx.execute("UPDATE research_threads SET status='Closed', closed_at=?1 WHERE thread_ref=?2 AND status='Open'", params![self.clock.now().to_rfc3339(),id.to_string()])?;
        if changed == 1 {
            tx.execute("INSERT OR IGNORE INTO research_close_hooks(thread_ref,note_id,outcome) VALUES(?1,?2,'pending')", params![id.to_string(), note.0.to_string()])?;
        }
        tx.commit()?;
        drop(db);
        if changed == 1 {
            hook.thread_closed(id, note);
            if !hook.records_outcome() {
                let db = self.db.lock().map_err(|_| ThreadError::Poisoned)?;
                db.connection().execute(
                    "UPDATE research_close_hooks SET outcome='complete' WHERE thread_ref=?1",
                    [id.to_string()],
                )?;
            }
        }
        Ok(note)
    }
}
