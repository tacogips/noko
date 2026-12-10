//! Exclusive ownership and restart recovery for the local bot host.
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

use noko_bot::{
    epochs::EpochError,
    ids::BotKind,
    store::{BotStore, SqliteBotStore, StoreError},
};
use noko_clock::{Clock, SystemClock};
use noko_flock::{FlockError, LockFile, LockMode};
use noko_sqlitex::{Database, SqlitexError, TransactionBehavior};
use rusqlite::{OptionalExtension, params};
use uuid::Uuid;

use crate::{
    inbox::{Inbox, InboxAnswer, InboxCommand, InboxEntry, InboxError, InboxStatus},
    monitor::{AnswerDisposition, DroneSupervisor},
    state::{EscalationAnswer, EscalationKind, EscalationRecord},
};

#[path = "host/direct_task_dispatch.rs"]
mod direct_task_dispatch;
pub use direct_task_dispatch::DirectTaskDispatch;

/// Errors acquiring or maintaining a host lease.
#[derive(Debug, thiserror::Error)]
pub enum HostError {
    #[error("direct task dispatch: {0}")]
    DirectDispatch(String),
    #[error(transparent)]
    Storage(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Lock(#[from] FlockError),
    #[error(transparent)]
    BotDatabase(#[from] noko_bot::schema::OpenError),
    #[error(transparent)]
    OrchestratorDatabase(#[from] crate::db::OpenError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Epoch(#[from] EpochError),
    #[error(transparent)]
    Inbox(#[from] InboxError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Sqlitex(#[from] SqlitexError),
    #[error("bot database path is not UTF-8")]
    InvalidBotPath,
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

/// A unique process host lease.
pub struct BotHostLease;

/// Holds the operating-system lock for the entire host lifetime.
pub struct HostGuard {
    lock: Arc<HostLock>,
    dispatch_lease_issued: bool,
    db: Database,
    host_id: Uuid,
    clock: Arc<dyn Clock>,
}

impl BotHostLease {
    /// Acquire the host lock, initialize bot identities and recover abandoned claims.
    pub fn try_acquire(app_root: &Path) -> Result<Option<HostGuard>, HostError> {
        let dir = app_root.join("bot");
        noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
        let lock = LockFile::open(&dir.join("host.lock"))?;
        if !lock.try_lock(LockMode::Exclusive)? {
            return Ok(None);
        }
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let bot_path = dir.join("bot.sqlite");
        let bots = SqliteBotStore::new(
            noko_bot::schema::open(&bot_path, clock.as_ref())?,
            clock.clone(),
        );
        let main = bots.ensure_bot(BotKind::Main, "main")?;
        bots.ensure_bot(BotKind::Knowledge, "knowledge")?;
        let path = dir.join("orchestrator.sqlite");
        // Initialize legacy inbox schemas before beginning the recovery transaction.
        let _inbox = Inbox::new(crate::db::open(&path, clock.as_ref())?, clock.clone())?;
        let mut db = crate::db::open(&path, clock.as_ref())?;
        let bot_path = bot_path.to_str().ok_or(HostError::InvalidBotPath)?;
        db.connection()
            .execute("ATTACH DATABASE ?1 AS botdb", [bot_path])?;
        let host_id = Uuid::now_v7();
        let now = clock.now().timestamp_millis();
        db.with_transaction(TransactionBehavior::Immediate, |tx| -> Result<(), HostError> {
            let conn = tx.connection();
            let bot_id = main.id.to_string();
            let (last, digest, receipts): (Option<i64>, String, String) = conn.query_row(
                "SELECT MAX(epoch), COALESCE((SELECT handover_digest FROM botdb.bot_session_epochs WHERE bot_id=?1 AND closed_at IS NULL), ''), COALESCE((SELECT active_receipts_json FROM botdb.bot_session_epochs WHERE bot_id=?1 AND closed_at IS NULL), '[]') FROM botdb.bot_session_epochs WHERE bot_id=?1",
                [&bot_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )?;
            let next = match last {
                Some(last) => last.checked_add(1).ok_or(EpochError::InvalidData)?,
                None => 0,
            };
            conn.execute("UPDATE botdb.bot_session_epochs SET closed_at=?2 WHERE bot_id=?1 AND closed_at IS NULL", params![bot_id, now])?;
            conn.execute("INSERT INTO botdb.bot_session_epochs VALUES (?1,?2,?3,NULL,?4,?5,?6)", params![bot_id, next, now, serde_json::to_string(&noko_bot::epochs::EpochReason::HostRestart)?, digest, receipts])?;
            conn.execute("UPDATE inbox SET status='pending',host_id=NULL,claimed_at=NULL WHERE status='claimed'", [])?;
            conn.execute("DELETE FROM bot_host_lease", [])?;
            conn.execute("INSERT INTO bot_host_lease VALUES (?1,?2,?3,?3)", params![host_id.to_string(), std::process::id(), now])?;
            Ok(())
        })?;
        db.connection().execute("DETACH DATABASE botdb", [])?;
        Ok(Some(HostGuard {
            lock: Arc::new(HostLock {
                _lock: lock,
                path,
                host_id,
                clock: clock.clone(),
            }),
            dispatch_lease_issued: false,
            db,
            host_id,
            clock,
        }))
    }
}

/// Exclusive dispatch authority. Its private lock keeps the host lease alive.
/// A host can issue at most one such authority during its lifetime.
pub struct HostDispatchLease {
    _lock: Arc<HostLock>,
    topic: Option<(
        noko_tasks::TopicId,
        Arc<Mutex<HashSet<noko_tasks::TopicId>>>,
    )>,
}

/// Issues at most one live dispatch authority for each topic under one host lock.
#[derive(Clone)]
pub struct HostDispatchCoordinator {
    lock: Arc<HostLock>,
    topics: Arc<Mutex<HashSet<noko_tasks::TopicId>>>,
}

impl HostDispatchCoordinator {
    /// Persist an accepted task dispatch while retaining the host lock.
    /// Replays must match the original drone and command.
    pub fn accept_task_dispatch(
        &self,
        item: &noko_tasks::WorkItemId,
        epoch: u64,
        drone: crate::ids::DroneId,
        command: &InboxCommand,
    ) -> Result<crate::ids::InboxId, HostError> {
        let inbox = Inbox::new(
            crate::db::open(&self.lock.path, self.lock.clock.as_ref())?,
            self.lock.clock.clone(),
        )?;
        Ok(inbox.accept_task_dispatch(item, epoch, drone, command)?)
    }

    /// Accept an autonomous dispatch with its reserved token budget.
    pub fn accept_budgeted_task_dispatch(
        &self,
        item: &noko_tasks::WorkItemId,
        epoch: u64,
        drone: crate::ids::DroneId,
        command: &InboxCommand,
        token_limit: u64,
    ) -> Result<crate::ids::InboxId, HostError> {
        let inbox = Inbox::new(
            crate::db::open(&self.lock.path, self.lock.clock.as_ref())?,
            self.lock.clock.clone(),
        )?;
        Ok(inbox.accept_budgeted_task_dispatch(item, epoch, drone, command, token_limit)?)
    }

    pub fn acceptance_reader(&self) -> HostAcceptanceReader {
        HostAcceptanceReader {
            lock: self.lock.clone(),
        }
    }

    pub fn take_topic_lease(&self, topic: &noko_tasks::TopicId) -> Option<HostDispatchLease> {
        let mut topics = self.topics.lock().ok()?;
        if !topics.insert(topic.clone()) {
            return None;
        }
        Some(HostDispatchLease {
            _lock: self.lock.clone(),
            topic: Some((topic.clone(), self.topics.clone())),
        })
    }
}

impl HostDispatchLease {
    pub(crate) fn permits(&self, topic: &noko_tasks::TopicId) -> bool {
        self.topic.as_ref().is_none_or(|(bound, _)| bound == topic)
    }
}

impl Drop for HostDispatchLease {
    fn drop(&mut self) {
        if let Some((topic, topics)) = &self.topic
            && let Ok(mut topics) = topics.lock()
        {
            topics.remove(topic);
        }
    }
}

/// Read-only acceptance authority retaining the same exclusive host lease.
#[derive(Clone)]
pub struct HostAcceptanceReader {
    lock: Arc<HostLock>,
}

impl HostAcceptanceReader {
    pub fn task_dispatch_accepted(
        &self,
        item: &noko_tasks::WorkItemId,
        epoch: u64,
        drone: crate::ids::DroneId,
    ) -> Result<bool, HostError> {
        let db = crate::db::open(&self.lock.path, self.lock.clock.as_ref())?;
        let direct: Option<String> = db
            .connection()
            .query_row(
                "SELECT drone FROM direct_task_dispatch WHERE item=?1 AND epoch=?2",
                params![item.0.to_string(), epoch.to_string()],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(accepted_drone) = direct {
            if accepted_drone != drone.to_string() {
                return Err(HostError::DirectDispatch("dispatch drone mismatch".into()));
            }
            return Ok(true);
        }
        let inbox = Inbox::new(
            crate::db::open(&self.lock.path, self.lock.clock.as_ref())?,
            self.lock.clock.clone(),
        )?;
        Ok(inbox.task_dispatch_accepted(item, epoch, drone)?)
    }
}

// The row and the flock share the same lifetime, including scheduler holders.
struct HostLock {
    _lock: LockFile,
    path: PathBuf,
    host_id: Uuid,
    clock: Arc<dyn Clock>,
}

impl Drop for HostLock {
    fn drop(&mut self) {
        if let Ok(db) = crate::db::open(&self.path, self.clock.as_ref()) {
            let _ = db.connection().execute(
                "DELETE FROM bot_host_lease WHERE host_id=?1",
                [self.host_id.to_string()],
            );
        }
    }
}

impl HostGuard {
    /// Obtain an acceptance reader without relinquishing host ownership.
    #[must_use]
    pub fn acceptance_reader(&self) -> HostAcceptanceReader {
        HostAcceptanceReader {
            lock: self.lock.clone(),
        }
    }
    /// Transfer the unique scheduler authority while retaining the host lock.
    pub fn take_dispatch_lease(&mut self) -> Option<HostDispatchLease> {
        if self.dispatch_lease_issued {
            return None;
        }
        self.dispatch_lease_issued = true;
        Some(HostDispatchLease {
            _lock: self.lock.clone(),
            topic: None,
        })
    }

    /// Convert the unique host authority into topic-scoped dispatch authorities.
    pub fn into_topic_coordinator(mut self) -> Option<HostDispatchCoordinator> {
        self.take_topic_coordinator()
    }

    /// Issue the unique topic coordinator while retaining the running host guard.
    pub fn take_topic_coordinator(&mut self) -> Option<HostDispatchCoordinator> {
        if self.dispatch_lease_issued {
            return None;
        }
        self.dispatch_lease_issued = true;
        Some(HostDispatchCoordinator {
            lock: self.lock.clone(),
            topics: Arc::new(Mutex::new(HashSet::new())),
        })
    }

    /// Persist acceptance of a task and epoch before dispatching its command.
    pub fn accept_task_dispatch(
        &self,
        item: &noko_tasks::WorkItemId,
        epoch: u64,
        drone: crate::ids::DroneId,
        command: &InboxCommand,
    ) -> Result<crate::ids::InboxId, HostError> {
        let inbox = Inbox::new(
            crate::db::open(&self.lock.path, self.clock.as_ref())?,
            self.clock.clone(),
        )?;
        Ok(inbox.accept_task_dispatch(item, epoch, drone, command)?)
    }

    /// Read the durable task acceptance owned by this host's inbox.
    pub fn task_dispatch_accepted(
        &self,
        item: &noko_tasks::WorkItemId,
        epoch: u64,
        drone: crate::ids::DroneId,
    ) -> Result<bool, HostError> {
        let inbox = Inbox::new(
            crate::db::open(&self.lock.path, self.clock.as_ref())?,
            self.clock.clone(),
        )?;
        Ok(inbox.task_dispatch_accepted(item, epoch, drone)?)
    }

    /// The UUID identifying this host incarnation.
    #[must_use]
    pub fn host_id(&self) -> Uuid {
        self.host_id
    }

    /// Dispatch a claimed control command. Other commands remain claimed for the
    /// host's routing loop to process. The supervisor serializes answer resolution.
    pub async fn dispatch_control(
        &self,
        inbox: &Inbox,
        supervisor: &DroneSupervisor,
        entry: &InboxEntry,
    ) -> Result<bool, HostError> {
        if !matches!(entry.status, InboxStatus::Claimed { host_id, .. } if host_id == self.host_id)
        {
            return Err(InboxError::NotClaimed.into());
        }
        let outcome = match &entry.command {
            InboxCommand::Answer {
                drone,
                request_id,
                answer,
            } => {
                let value = match answer {
                    InboxAnswer::Typed(value) => value.clone(),
                    InboxAnswer::Legacy(value) => {
                        use rusqlite::OptionalExtension;
                        let record: Option<String> = self.db.connection().query_row(
                            "SELECT e.record_json FROM escalations e JOIN drones d ON d.id=e.drone WHERE e.drone=?1 AND e.request_id=?2 AND e.attempt=json_extract(d.record_json, '$.attempt')",
                            params![drone.to_string(), request_id.to_string()], |row| row.get(0),
                        ).optional()?;
                        let escalation: Option<EscalationRecord> =
                            record.map(|s| serde_json::from_str(&s)).transpose()?;
                        let is_option = escalation.as_ref().is_some_and(|e| match &e.kind {
                            EscalationKind::Question { options, .. } => options.contains(value),
                            EscalationKind::StallExhausted | EscalationKind::HardTimeout => {
                                value == "retry"
                            }
                            _ => false,
                        });
                        if is_option {
                            EscalationAnswer::OptionId(value.clone())
                        } else {
                            EscalationAnswer::Text(value.clone())
                        }
                    }
                };
                supervisor.answer(*drone, request_id.clone(), value).await.map(|disposition| {
                    serde_json::json!({"retry_requested": disposition == AnswerDisposition::RetryRequested})
                })
            }
            InboxCommand::Cancel { drone } => supervisor
                .cancel(*drone)
                .await
                .map(|()| serde_json::Value::Null),
            _ => return Ok(false),
        };
        match outcome {
            Ok(result) => inbox.complete(entry.id, self.host_id, &result)?,
            Err(error) => inbox.fail(entry.id, self.host_id, &error.to_string())?,
        }
        Ok(true)
    }

    /// Dispatch a claimed send with an identity reserved for this inbox item.
    /// The caller may retry this after a host restart with the same entry.
    pub async fn dispatch_send(
        &self,
        inbox: &Inbox,
        bot: &mut crate::send::MainBot<'_>,
        entry: &InboxEntry,
    ) -> Result<bool, HostError> {
        if !matches!(entry.status, InboxStatus::Claimed { host_id, .. } if host_id == self.host_id)
        {
            return Err(InboxError::NotClaimed.into());
        }
        let InboxCommand::Send(send) = &entry.command else {
            return Ok(false);
        };
        // Until the launch pipeline can enforce the reservation, never launch a
        // budgeted command through the unmetered ordinary send path.
        if self.reject_unenforceable_budget(inbox, entry)? {
            return Ok(true);
        }
        let drone_id = inbox.drone_for_dispatch(entry.id)?;
        let (force_local, pin) = match &send.placement {
            crate::inbox::Placement::Auto => (false, None),
            crate::inbox::Placement::Local => (true, None),
            crate::inbox::Placement::Node(node) => (false, Some(node.clone())),
        };
        let request = crate::send::SendInstruction {
            instruction: send.text.clone(),
            topic: send.topic.clone(),
            git_root: None,
            cwd: send.cwd.clone(),
            workflow_hint: send.workflow_hint.clone(),
            followup_of: send.after.clone(),
            params: serde_json::Value::Null,
            force_local,
            pin,
        };
        match bot.send_with_drone_id(request, drone_id).await {
            Ok(outcome) => {
                let result = match outcome {
                    crate::send::SendOutcome::DroneDispatched {
                        drone_id,
                        topic,
                        output_ref,
                        ..
                    } => {
                        serde_json::json!({"kind":"DroneDispatched", "drone_id":drone_id, "topic":topic, "output_ref":output_ref})
                    }
                    crate::send::SendOutcome::ResearchHandedOff { thread_ref, topic } => {
                        serde_json::json!({"kind":"ResearchHandedOff", "thread_ref":thread_ref, "topic":topic})
                    }
                    crate::send::SendOutcome::ApprovalRequired {
                        proposal_id,
                        preview,
                    } => {
                        serde_json::json!({"kind":"ApprovalRequired", "proposal_id":proposal_id, "preview":preview})
                    }
                };
                inbox.complete(entry.id, self.host_id, &result)?;
            }
            Err(error) => inbox.fail(entry.id, self.host_id, &error.to_string())?,
        }
        Ok(true)
    }

    /// Fail a claimed budgeted send until its launch path can enforce the limit.
    pub fn reject_unenforceable_budget(
        &self,
        inbox: &Inbox,
        entry: &InboxEntry,
    ) -> Result<bool, HostError> {
        if inbox.task_dispatch_token_limit(entry.id)?.is_some() {
            inbox.fail(entry.id, self.host_id, "budgeted task launch unavailable")?;
            return Ok(true);
        }
        Ok(false)
    }

    /// Refresh the durable heartbeat while holding the lock.
    pub fn heartbeat(&self) -> Result<(), HostError> {
        self.db.connection().execute(
            "UPDATE bot_host_lease SET heartbeat_at=?1 WHERE host_id=?2",
            params![
                self.clock.now().timestamp_millis(),
                self.host_id.to_string()
            ],
        )?;
        Ok(())
    }
}

/// Probe the lock without waiting for a running host.
pub fn is_host_running(app_root: &Path) -> Result<bool, HostError> {
    let dir = app_root.join("bot");
    if !dir.join("host.lock").exists() {
        return Ok(false);
    }
    let lock = LockFile::open(&dir.join("host.lock"))?;
    if lock.try_lock(LockMode::Exclusive)? {
        lock.unlock()?;
        Ok(false)
    } else {
        Ok(true)
    }
}

#[cfg(test)]
mod budget_tests {
    use super::*;
    use crate::inbox::{Placement, SendInstruction};

    #[test]
    fn budgeted_send_is_failed_before_unmetered_dispatch() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let host = BotHostLease::try_acquire(&root).unwrap().unwrap();
        let inbox = Inbox::new(
            crate::db::open(&root.join("bot/orchestrator.sqlite"), host.clock.as_ref()).unwrap(),
            host.clock.clone(),
        )
        .unwrap();
        let item = noko_tasks::WorkItemId(uuid::Uuid::now_v7());
        let drone = crate::ids::DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
        let command = InboxCommand::Send(SendInstruction {
            text: "synthetic".into(),
            topic: None,
            workflow_hint: None,
            after: vec![],
            placement: Placement::Local,
            detach: true,
            cwd: None,
        });
        let id = inbox
            .accept_budgeted_task_dispatch(&item, 1, drone, &command, 10)
            .unwrap();
        let entry = inbox.claim_next(host.host_id()).unwrap().unwrap();
        assert!(host.reject_unenforceable_budget(&inbox, &entry).unwrap());
        assert!(matches!(
            inbox.get(id).unwrap().unwrap().status,
            InboxStatus::Failed { .. }
        ));
    }
}
