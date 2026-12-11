use crate::{TopicId, WorkItem, WorkItemId};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TaskOrigin {
    Planned,
    Discovery { cycle: u32, drone_id: String },
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskLease {
    pub drone_id: String,
    pub attempt_epoch: u64,
    pub leased_until_ms: i64,
}
#[derive(Debug, Clone)]
pub struct TaskScheduling {
    pub topic: TopicId,
    pub repo_id: String,
    pub category: String,
    pub priority: i64,
    pub depends_on: Vec<WorkItemId>,
    pub conflict_zones: Vec<String>,
    pub approved: bool,
    pub max_attempts: u32,
    pub max_merge_failures: u32,
}
#[derive(Debug, Clone)]
pub struct ClaimTaskRequest {
    pub topic: TopicId,
    pub drone_id: String,
    pub primary_categories: Vec<String>,
    pub fallback_categories: Vec<String>,
    pub current_slots: u32,
    pub integration_red: bool,
    pub tasks_submitted: u32,
    pub retire_after_tasks: u32,
    pub tasks_completed: u32,
    pub max_tasks: u32,
    pub token_budget_exhausted: bool,
    pub leased_until_ms: i64,
}
#[derive(Debug, Clone)]
pub struct ClaimedWorkItem {
    pub item: WorkItem,
    pub lease: TaskLease,
    pub fallback: bool,
}
/// A dispatch whose acceptance must be reconciled after an interrupted host call.
#[derive(Debug, Clone)]
pub struct PendingDispatchIntent {
    pub item: WorkItemId,
    pub drone_id: String,
    pub epoch: u64,
}
/// Proof that a topic-scoped local outbox was drained and remains fenced.
///
/// ```compile_fail
/// # use noko_tasks::{OutboxDrainToken, TopicId};
/// let token = OutboxDrainToken {
///     topic: TopicId::new("topic:x").unwrap(),
///     fence: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
/// };
/// ```
#[derive(Debug)]
pub struct OutboxDrainToken {
    pub(crate) topic: TopicId,
    pub(crate) fence: std::sync::Arc<std::sync::atomic::AtomicBool>,
    pub(crate) cutoff_ms: Option<i64>,
}

impl OutboxDrainToken {
    /// Latest lease deadline covered by the durable producer fence.
    pub fn cutoff_ms(&self) -> Option<i64> {
        self.cutoff_ms
    }
}

impl Drop for OutboxDrainToken {
    fn drop(&mut self) {
        self.fence
            .store(false, std::sync::atomic::Ordering::Release);
    }
}

/// A local, topic-scoped outbox whose producers and reaper share one authority.
/// It does not represent or drain any remote outbox.
pub struct TopicOutbox<T> {
    topic: TopicId,
    queue: std::sync::Mutex<std::collections::VecDeque<T>>,
    fence: std::sync::Arc<std::sync::atomic::AtomicBool>,
    database: Option<std::sync::Arc<std::sync::Mutex<noko_sqlitex::Database>>>,
    _authority: Option<std::sync::Arc<noko_flock::LockFile>>,
}

impl<T> TopicOutbox<T> {
    /// Create a local outbox dedicated to the supplied topic.
    #[cfg(feature = "test-fixtures")]
    pub(crate) fn new(topic: TopicId) -> Self {
        Self {
            topic,
            queue: std::sync::Mutex::new(std::collections::VecDeque::new()),
            fence: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
            database: None,
            _authority: None,
        }
    }

    pub(crate) fn with_database(
        topic: TopicId,
        database: std::sync::Arc<std::sync::Mutex<noko_sqlitex::Database>>,
        authority: Option<std::sync::Arc<noko_flock::LockFile>>,
    ) -> Self {
        Self {
            topic,
            queue: std::sync::Mutex::new(std::collections::VecDeque::new()),
            fence: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
            database: Some(database),
            _authority: authority,
        }
    }

    /// Persist a producer message only while its task attempt remains current.
    pub fn enqueue_fenced(
        &self,
        item: &WorkItemId,
        epoch: u64,
        message: T,
    ) -> Result<(), crate::TaskError>
    where
        T: Serialize,
    {
        use rusqlite::{OptionalExtension, params};
        let _queue = self
            .queue
            .lock()
            .map_err(|_| crate::TaskError::LockPoisoned)?;
        if self.fence.load(std::sync::atomic::Ordering::Acquire) {
            return Err(crate::TaskError::InvalidInput("outbox draining".into()));
        }
        let mut db = self
            .database
            .as_ref()
            .ok_or_else(|| crate::TaskError::InvalidInput("outbox is not durable".into()))?
            .lock()
            .map_err(|_| crate::TaskError::LockPoisoned)?;
        let epoch = i64::try_from(epoch)
            .map_err(|_| crate::TaskError::InvalidInput("invalid epoch".into()))?;
        let payload = serde_json::to_string(&message)?;
        db.with_transaction(noko_sqlitex::TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let current: Option<i64> = c.query_row("SELECT a.epoch FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND a.item_id=?2 AND w.status='\"InProgress\"'", params![self.topic.as_str(), item.0.to_string()], |r| r.get(0)).optional()?;
            let fenced: Option<i64> = c.query_row("SELECT epoch FROM topic_outbox_fences WHERE topic=?1 AND item_id=?2", params![self.topic.as_str(), item.0.to_string()], |r| r.get(0)).optional()?;
            if current != Some(epoch) || fenced.is_some_and(|f| epoch <= f) {
                return Err(crate::TaskError::InvalidInput("stale outbox producer epoch".into()));
            }
            c.execute("INSERT INTO topic_outbox_messages(topic,item_id,epoch,payload) VALUES (?1,?2,?3,?4)", params![self.topic.as_str(), item.0.to_string(), epoch, payload])?;
            Ok(())
        })
    }

    /// Deliver persisted messages and fence attempts with leases expired at `cutoff_ms`.
    /// Delivery may be repeated if the transaction fails or the process stops before commit.
    pub fn drain_fenced(
        &self,
        cutoff_ms: i64,
        mut deliver: impl FnMut(&T) -> Result<(), crate::TaskError>,
    ) -> Result<Option<OutboxDrainToken>, crate::TaskError>
    where
        T: serde::de::DeserializeOwned,
    {
        let _queue = self
            .queue
            .lock()
            .map_err(|_| crate::TaskError::LockPoisoned)?;
        if self.fence.load(std::sync::atomic::Ordering::Acquire) {
            return Ok(None);
        }
        let database = self
            .database
            .as_ref()
            .ok_or_else(|| crate::TaskError::InvalidInput("outbox is not durable".into()))?;
        // Do not hold the database mutex while invoking a producer's delivery callback.
        // Delivery is at-least-once: a crash after the callback can replay the message.
        loop {
            use rusqlite::OptionalExtension;
            let next = {
                let db = database
                    .lock()
                    .map_err(|_| crate::TaskError::LockPoisoned)?;
                db.connection().query_row("SELECT id,payload FROM topic_outbox_messages WHERE topic=?1 ORDER BY id LIMIT 1", [self.topic.as_str()], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))).optional()?
            };
            if let Some((id, payload)) = next {
                deliver(&serde_json::from_str(&payload)?)?;
                let db = database
                    .lock()
                    .map_err(|_| crate::TaskError::LockPoisoned)?;
                db.connection().execute(
                    "DELETE FROM topic_outbox_messages WHERE topic=?1 AND id=?2",
                    rusqlite::params![self.topic.as_str(), id],
                )?;
                continue;
            }
            let mut db = database
                .lock()
                .map_err(|_| crate::TaskError::LockPoisoned)?;
            let empty = db.with_transaction(noko_sqlitex::TransactionBehavior::Immediate, |tx| {
                let c = tx.connection();
                let queued: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM topic_outbox_messages WHERE topic=?1)", [self.topic.as_str()], |r| r.get(0))?;
                if queued { return Ok(false); }
                c.execute("INSERT INTO topic_outbox_fences(topic,item_id,epoch) SELECT a.topic,a.item_id,a.epoch FROM autonomous_tasks a JOIN work_items w ON w.id=a.item_id WHERE a.topic=?1 AND a.leased_until<=?2 AND w.status='\"InProgress\"' AND a.dispatch_state='dispatched' ON CONFLICT(topic,item_id) DO UPDATE SET epoch=MAX(epoch,excluded.epoch)", rusqlite::params![self.topic.as_str(), cutoff_ms])?;
                Ok::<_, crate::TaskError>(true)
            })?;
            if empty {
                break;
            }
        }
        self.fence.store(true, std::sync::atomic::Ordering::Release);
        Ok(Some(OutboxDrainToken {
            topic: self.topic.clone(),
            fence: self.fence.clone(),
            cutoff_ms: Some(cutoff_ms),
        }))
    }

    /// Construct an isolated outbox for test fixtures only.
    #[cfg(feature = "test-fixtures")]
    pub fn for_test(topic: TopicId) -> Self {
        Self::new(topic)
    }

    pub(crate) fn topic(&self) -> &TopicId {
        &self.topic
    }
    pub(crate) fn fence(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        self.fence.clone()
    }

    /// Queue a message, or return it unchanged while the reaper holds the fence.
    #[cfg(feature = "test-fixtures")]
    pub fn enqueue(&self, message: T) -> Result<(), T> {
        if self.database.is_some() {
            return Err(message);
        }
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if self.fence.load(std::sync::atomic::Ordering::Acquire) {
            return Err(message);
        }
        queue.push_back(message);
        Ok(())
    }

    /// Deliver every queued message before issuing a single-use reaper token.
    /// A failed delivery remains queued, and no token is issued.
    #[cfg(feature = "test-fixtures")]
    pub fn drain<E>(
        &self,
        mut deliver: impl FnMut(&T) -> Result<(), E>,
    ) -> Result<Option<OutboxDrainToken>, E> {
        if self.database.is_some() {
            return Ok(None);
        }
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if self.fence.load(std::sync::atomic::Ordering::Acquire) {
            return Ok(None);
        }
        while let Some(message) = queue.front() {
            deliver(message)?;
            queue.pop_front();
        }
        self.fence.store(true, std::sync::atomic::Ordering::Release);
        Ok(Some(OutboxDrainToken {
            topic: self.topic.clone(),
            fence: self.fence.clone(),
            cutoff_ms: None,
        }))
    }
}
#[derive(Debug, Clone)]
pub struct DiscoveredItemRequest {
    pub topic: TopicId,
    pub parent: WorkItemId,
    pub repo_id: String,
    pub category: String,
    pub title: String,
    pub test_id: String,
    pub spec_ref: Option<String>,
    pub failure_class: String,
    /// Sanitized evidence retained with the discovery finding.
    pub excerpt: String,
    pub cycle: u32,
    pub drone_id: String,
    pub max_attempts: u32,
    pub max_merge_failures: u32,
}
#[derive(Debug, Clone)]
pub enum MergeOutcome {
    NeedsReReview,
    RegressionPassed,
    /// The reviewed commit is already reachable from the integration tip.
    AlreadyContained {
        new_tip_sha: String,
    },
    Merged {
        new_tip_sha: String,
    },
    StaleBase {
        current_tip_sha: String,
    },
    Conflict {
        summary: String,
    },
    TestFailed {
        summary: String,
    },
    RegressionFailed {
        revert_sha: String,
    },
}

#[derive(Debug, Clone)]
pub struct ReviewClaim {
    pub item: WorkItem,
    pub epoch: u64,
    pub head_sha: String,
    pub reviewer_id: String,
}

#[derive(Debug, Clone)]
pub struct ReviewVerdict {
    pub passed: bool,
    pub diff_within_zones: bool,
    pub writes_workspace: bool,
}

#[derive(Debug, Clone)]
pub struct MergeIntentRecord {
    pub item: WorkItemId,
    pub epoch: u64,
    pub topic: TopicId,
    pub base_sha: String,
    pub candidate_sha: String,
    pub patch_matches_reviewed: bool,
}
