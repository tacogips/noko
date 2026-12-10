//! Distillation of archived research conversations into durable knowledge notes.
use crate::{
    archetypes::DistillProposals,
    ids::ThreadRef,
    knowledge_bot::{ResearchThreadStore, ThreadClosedHook, ThreadError, ThreadStatus},
    launcher::{StructuredTurn, TurnKind, TurnRunner},
};
use noko_bot::{
    ids::BotId,
    jobs::{JobKind, SqliteJobLedger},
};
use noko_knowledge::{DistillOutcome, DistillRequest, KnowledgeStore, NoteCategory, NoteId};
use noko_redact::Redactor;
use noko_sqlitex::Database;
use rusqlite::{OptionalExtension, params};
use serde_json::json;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS distill_ledger (thread_ref TEXT NOT NULL, proposal_sha256 TEXT NOT NULL, outcome TEXT NOT NULL, note_id TEXT NOT NULL, PRIMARY KEY(thread_ref, proposal_sha256)); CREATE TABLE IF NOT EXISTS distill_pending (thread_ref TEXT PRIMARY KEY, proposals TEXT NOT NULL);";

/// Counts returned to callers without exposing generated content.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct DistillCounts {
    pub created: usize,
    pub updated: usize,
    pub skipped: usize,
    /// Threads that failed during upkeep and remain eligible for a later retry.
    pub failed: usize,
}

/// Errors in the distillation pipeline.
#[derive(Debug, thiserror::Error)]
pub enum DistillError {
    #[error(transparent)]
    Thread(#[from] ThreadError),
    #[error(transparent)]
    Knowledge(#[from] noko_knowledge::KnowledgeError),
    #[error(transparent)]
    Turn(#[from] crate::launcher::TurnError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Job(#[from] noko_bot::jobs::JobError),
    #[error("distillation database lock poisoned")]
    Lock,
    #[error("invalid archived thread or period")]
    Invalid,
    #[error("distillation runtime could not be started")]
    Runtime,
}

/// Coordinates structured distillation and the persistent proposal ledger.
pub struct Distiller {
    db: Mutex<Database>,
    threads: Arc<ResearchThreadStore>,
    knowledge: Arc<dyn KnowledgeStore + Send + Sync>,
    turns: Arc<dyn TurnRunner>,
    redactor: Redactor,
    serial: tokio::sync::Mutex<()>,
}
impl Distiller {
    /// Open the ledger, including on databases created before this migration was populated.
    pub fn new(
        db: Database,
        threads: Arc<ResearchThreadStore>,
        knowledge: Arc<dyn KnowledgeStore + Send + Sync>,
        turns: Arc<dyn TurnRunner>,
        redactor: Redactor,
    ) -> Result<Arc<Self>, DistillError> {
        db.connection().execute_batch(MIGRATION_SQL)?;
        let worker = Arc::new(Self {
            db: Mutex::new(db),
            threads,
            knowledge,
            turns,
            redactor,
            serial: tokio::sync::Mutex::new(()),
        });
        worker.recover_pending()?;
        Ok(worker)
    }
    /// Run a structured turn over the bounded archived transcript and apply its proposals.
    pub async fn distill(
        &self,
        thread: ThreadRef,
        note: NoteId,
    ) -> Result<DistillCounts, DistillError> {
        let _guard = self.serial.lock().await;
        let meta = self.threads.get(thread)?.ok_or(DistillError::Invalid)?;
        if meta.status != ThreadStatus::Closed || meta.chat_log_note != Some(note) {
            return Err(DistillError::Invalid);
        }
        let source = self
            .knowledge
            .get_note(note)?
            .ok_or(DistillError::Invalid)?;
        if source.category != NoteCategory::ChatLog {
            return Err(DistillError::Invalid);
        }
        let pending: Option<String> = {
            let db = self.db.lock().map_err(|_| DistillError::Lock)?;
            db.connection()
                .query_row(
                    "SELECT proposals FROM distill_pending WHERE thread_ref=?1",
                    [thread.to_string()],
                    |row| row.get(0),
                )
                .optional()?
        };
        let proposals: DistillProposals = if let Some(pending) = pending {
            serde_json::from_str(&pending)?
        } else {
            let transcript = self.redactor.redact_str(&source.body_markdown);
            let mut end = transcript.len().min(64 * 1024);
            while !transcript.is_char_boundary(end) {
                end -= 1;
            }
            let value = self
                .turns
                .run_structured(StructuredTurn {
                    kind: TurnKind::Distill,
                    topic: meta.topic.clone(),
                    input: json!({"transcript": &transcript[..end]}),
                    timeout: Duration::from_secs(120),
                })
                .await?;
            let mut proposals: DistillProposals = serde_json::from_value(value)?;
            for proposal in &mut proposals.proposals {
                proposal.title = self.redactor.redact_str(&proposal.title);
                proposal.body_markdown = self.redactor.redact_str(&proposal.body_markdown);
                proposal.notebook = self.redactor.redact_str(&proposal.notebook);
                for tag in &mut proposal.tags {
                    tag.value = self.redactor.redact_str(&tag.value);
                }
                if normalized_note_slug(&proposal.title).is_empty()
                    || proposal.notebook.trim().is_empty()
                {
                    return Err(DistillError::Invalid);
                }
            }
            let mut db = self.db.lock().map_err(|_| DistillError::Lock)?;
            let tx = db.connection_mut().transaction()?;
            tx.execute(
                "DELETE FROM distill_ledger WHERE thread_ref=?1 AND proposal_sha256='complete'",
                [thread.to_string()],
            )?;
            tx.execute(
                "INSERT INTO distill_pending(thread_ref,proposals) VALUES(?1,?2)",
                params![thread.to_string(), serde_json::to_string(&proposals)?],
            )?;
            tx.commit()?;
            proposals
        };
        let mut counts = DistillCounts::default();
        if proposals.proposals.is_empty() {
            let db = self.db.lock().map_err(|_| DistillError::Lock)?;
            db.connection().execute(
                "INSERT OR IGNORE INTO distill_ledger(thread_ref,proposal_sha256,outcome,note_id) VALUES(?1,'empty','empty','')",
                [thread.to_string()],
            )?;
        }
        for proposal in proposals.proposals {
            let bytes = serde_json::to_vec(&proposal)?;
            let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
            let hash: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
            let mut db = self.db.lock().map_err(|_| DistillError::Lock)?;
            let tx = db
                .connection_mut()
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let exists = tx
                .query_row(
                    "SELECT 1 FROM distill_ledger WHERE thread_ref=?1 AND proposal_sha256=?2",
                    params![thread.to_string(), hash],
                    |_| Ok(()),
                )
                .optional()?
                .is_some();
            if exists {
                counts.skipped += 1;
                continue;
            }
            let mut title = self.redactor.redact_str(&proposal.title);
            let slug = normalized_note_slug(&title);
            if slug.is_empty() || proposal.notebook.trim().is_empty() {
                return Err(DistillError::Invalid);
            }
            let topic = meta.topic.to_string();
            let existing = self.knowledge.find_note_by_key(
                &source.library,
                &proposal.notebook,
                Some(&topic),
                &slug,
            )?;
            let expected_revision = if let Some(old) = existing {
                title = old.title;
                Some(old.revision)
            } else {
                None
            };
            let outcome = self.knowledge.distill_into_category(DistillRequest {
                source_chat_log: note,
                library: source.library.clone(),
                notebook: proposal.notebook,
                title,
                body_markdown: proposal.body_markdown,
                topic: Some(topic),
                tags: proposal
                    .tags
                    .into_iter()
                    .map(|t| (t.class, t.value))
                    .collect(),
                expected_revision,
            })?;
            let (label, id) = match outcome {
                DistillOutcome::Created(id) => {
                    counts.created += 1;
                    ("created", id)
                }
                DistillOutcome::Updated(id, _) => {
                    counts.updated += 1;
                    ("updated", id)
                }
                DistillOutcome::SkippedProtected(id) => {
                    counts.skipped += 1;
                    ("skipped-protected", id)
                }
            };
            tx.execute("INSERT INTO distill_ledger(thread_ref,proposal_sha256,outcome,note_id) VALUES(?1,?2,?3,?4)", params![thread.to_string(), hash, label, id.0.to_string()])?;
            tx.commit()?;
        }
        {
            let mut db = self.db.lock().map_err(|_| DistillError::Lock)?;
            let tx = db.connection_mut().transaction()?;
            tx.execute("INSERT OR REPLACE INTO distill_ledger(thread_ref,proposal_sha256,outcome,note_id) VALUES(?1,'complete','complete','')", [thread.to_string()])?;
            tx.execute(
                "DELETE FROM distill_pending WHERE thread_ref=?1",
                [thread.to_string()],
            )?;
            tx.commit()?;
        }
        Ok(counts)
    }
    /// Process up to 30 supplied daily periods in chronological order.
    pub async fn upkeep(
        &self,
        periods: &[String],
        ledger: &SqliteJobLedger,
        bot: BotId,
    ) -> Result<DistillCounts, DistillError> {
        let mut counts = DistillCounts::default();
        let mut periods = periods.iter().collect::<Vec<_>>();
        periods.sort_unstable();
        periods.dedup();
        let mut processed = 0;
        for period in periods {
            if !valid_date(period) {
                return Err(DistillError::Invalid);
            }
            if processed == 30 {
                break;
            }
            if !ledger.record_and_check(bot, JobKind::Upkeep, &format!("distill:{period}"))? {
                continue;
            }
            processed += 1;
            let threads: Vec<(String, String)> = {
                let db = self.db.lock().map_err(|_| DistillError::Lock)?;
                let mut stmt = db.connection().prepare("SELECT thread_ref, chat_log_note FROM research_threads t WHERE status='Closed' AND chat_log_note IS NOT NULL AND substr(closed_at,1,10)<=?1 AND NOT EXISTS (SELECT 1 FROM distill_ledger l WHERE l.thread_ref=t.thread_ref AND l.proposal_sha256='complete') ORDER BY closed_at,thread_ref")?;
                let rows = stmt.query_map([period], |r| Ok((r.get(0)?, r.get(1)?)))?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            for (thread, note) in threads {
                let result = async {
                    let thread = thread.parse().map_err(|_| DistillError::Invalid)?;
                    let note =
                        NoteId(uuid::Uuid::parse_str(&note).map_err(|_| DistillError::Invalid)?);
                    self.distill(thread, note).await
                }
                .await;
                match result {
                    Ok(result) => {
                        counts.created += result.created;
                        counts.updated += result.updated;
                        counts.skipped += result.skipped;
                    }
                    Err(_) => counts.failed += 1,
                }
            }
        }
        Ok(counts)
    }
}
fn valid_date(date: &str) -> bool {
    let bytes = date.as_bytes();
    if bytes.len() != 10
        || bytes[4] != b'-'
        || bytes[7] != b'-'
        || !bytes
            .iter()
            .enumerate()
            .all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
    {
        return false;
    }
    let year: u32 = date[0..4].parse().unwrap_or(0);
    let month: u32 = date[5..7].parse().unwrap_or(0);
    let day: u32 = date[8..10].parse().unwrap_or(0);
    let leap = year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400));
    let max = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => 0,
    };
    year > 0 && day > 0 && day <= max
}
// Match the knowledge store's redaction-then-truncation order before lookup.
fn normalized_note_slug(title: &str) -> String {
    let mut end = title.len().min(200);
    while !title.is_char_boundary(end) {
        end -= 1;
    }
    noko_knowledge::note_slug(&title[..end])
}
impl Distiller {
    fn recover_pending(self: &Arc<Self>) -> Result<(), DistillError> {
        let pending = {
            let db = self.db.lock().map_err(|_| DistillError::Lock)?;
            let mut stmt = db.connection().prepare(
                "SELECT thread_ref,note_id FROM research_close_hooks WHERE outcome='pending'",
            )?;
            let rows =
                stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            rows.collect::<Result<Vec<_>, _>>()?
        };
        for (thread, note) in pending {
            let thread = thread.parse().map_err(|_| DistillError::Invalid)?;
            let note = NoteId(uuid::Uuid::parse_str(&note).map_err(|_| DistillError::Invalid)?);
            self.schedule(thread, note);
        }
        Ok(())
    }
    fn schedule(self: &Arc<Self>, thread: ThreadRef, note: NoteId) {
        let worker = Arc::clone(self);
        std::thread::spawn(move || {
            let result = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| DistillError::Runtime)
                .and_then(|runtime| runtime.block_on(worker.distill(thread, note)).map(|_| ()));
            if let Ok(db) = worker.db.lock() {
                let (outcome, error) = match result {
                    Ok(()) => ("complete", None),
                    Err(error) => ("failed", Some(error.to_string())),
                };
                if let Err(error) = db.connection().execute(
                    "UPDATE research_close_hooks SET outcome=?1,error=?2 WHERE thread_ref=?3",
                    params![outcome, error, thread.to_string()],
                ) {
                    eprintln!("failed to record distillation outcome: {error}");
                }
            }
        });
    }
}
impl ThreadClosedHook for Arc<Distiller> {
    fn thread_closed(&self, thread: ThreadRef, note: NoteId) {
        self.schedule(thread, note);
    }
    fn records_outcome(&self) -> bool {
        true
    }
}
