//! Synchronous task, hierarchy, and board storage.
mod autonomous;
mod autonomous_model;
mod autonomous_review;
mod board;
mod changes;
mod comments;
mod error;
mod integration_state;
mod links;
mod model;
mod schema;
mod topics;
mod tree;
mod validated_bundle;
pub use autonomous::DiscoveryTaskSnapshot;
pub use autonomous_model::*;
pub use error::TaskError;
pub use integration_state::IntegrationState;
pub use model::*;
use noko_clock::Clock;
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use std::{
    path::Path,
    sync::{Arc, Mutex, MutexGuard},
};
pub use topics::*;
pub use validated_bundle::{ValidatedBundle, validate_git_bundle_delta};

pub struct SqliteTaskStore {
    db: Arc<Mutex<Database>>,
    clock: Arc<dyn Clock>,
    outboxes: std::collections::HashMap<TopicId, Arc<std::sync::atomic::AtomicBool>>,
    authority_path: Option<std::path::PathBuf>,
    authority: Option<Arc<noko_flock::LockFile>>,
}
impl SqliteTaskStore {
    /// Read the task-side discovery inputs from one SQLite transaction.
    pub fn discovery_task_snapshot(
        &self,
        topic: &TopicId,
    ) -> Result<DiscoveryTaskSnapshot, TaskError> {
        autonomous::discovery_task_snapshot(self, topic)
    }
    pub fn open(path: &Path, clock: Arc<dyn Clock>) -> Result<Self, TaskError> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if let Ok(metadata) = std::fs::metadata(path)
                && metadata.nlink() != 1
            {
                return Err(TaskError::InvalidInput(
                    "hard-linked task databases cannot establish authority".into(),
                ));
            }
        }
        let options = SqliteOptions {
            max_supported_version: Some(13),
            require_jsonb: false,
            require_fts5: false,
            ..Default::default()
        };
        let mut db = Database::open(
            path,
            OpenMode::ReadWriteCreate,
            &options,
            Default::default(),
        )?;
        schema::initialize(&mut db)?;
        let canonical_path = path.canonicalize().map_err(TaskError::OutboxAuthorityIo)?;
        // A hard-linked database has more than one canonical pathname and would
        // otherwise acquire different authority files for the same SQLite file.
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if std::fs::metadata(&canonical_path)
                .map_err(TaskError::OutboxAuthorityIo)?
                .nlink()
                != 1
            {
                return Err(TaskError::InvalidInput(
                    "hard-linked task databases cannot establish authority".into(),
                ));
            }
        }
        let mut authority_path = canonical_path.into_os_string();
        authority_path.push(".outbox-authority.lock");
        Ok(Self {
            db: Arc::new(Mutex::new(db)),
            clock,
            outboxes: Default::default(),
            authority_path: Some(authority_path.into()),
            authority: None,
        })
    }
    /// Opens an existing task database without initializing or modifying it.
    pub fn open_read_only(path: &Path, clock: Arc<dyn Clock>) -> Result<Self, TaskError> {
        let options = SqliteOptions {
            max_supported_version: Some(13),
            require_jsonb: false,
            require_fts5: false,
            ..Default::default()
        };
        let db = Database::open(path, OpenMode::StrictReadOnly, &options, Default::default())?;
        Ok(Self {
            db: Arc::new(Mutex::new(db)),
            clock,
            outboxes: Default::default(),
            authority_path: None,
            authority: None,
        })
    }
    /// Bind a fixture outbox before sharing this store with consumers.
    /// A topic cannot be rebound while this store is alive.
    #[cfg(feature = "test-support")]
    pub fn bind_outbox<T>(&mut self, outbox: &TopicOutbox<T>) -> Result<(), TaskError> {
        use std::collections::hash_map::Entry;
        match self.outboxes.entry(outbox.topic().clone()) {
            Entry::Vacant(entry) => {
                entry.insert(outbox.fence());
                Ok(())
            }
            Entry::Occupied(_) => Err(TaskError::InvalidInput("topic outbox already bound".into())),
        }
    }
    /// Bind a durable topic outbox to this store. Serve owns the returned handle.
    pub fn create_topic_outbox<T>(&mut self, topic: TopicId) -> Result<TopicOutbox<T>, TaskError> {
        if self.outboxes.contains_key(&topic) {
            return Err(TaskError::InvalidInput("topic outbox already bound".into()));
        }
        if self.authority.is_none() {
            let path = self.authority_path.as_ref().ok_or_else(|| {
                TaskError::InvalidInput("read-only store cannot own an outbox".into())
            })?;
            let file = noko_flock::LockFile::open(path)?;
            if !file.try_lock(noko_flock::LockMode::Exclusive)? {
                return Err(TaskError::OutboxAuthorityHeld);
            }
            self.authority = Some(Arc::new(file));
        }
        let outbox = TopicOutbox::with_database(topic, self.db.clone(), self.authority.clone());
        use std::collections::hash_map::Entry;
        match self.outboxes.entry(outbox.topic().clone()) {
            Entry::Vacant(entry) => {
                entry.insert(outbox.fence());
            }
            Entry::Occupied(_) => {
                return Err(TaskError::InvalidInput("topic outbox already bound".into()));
            }
        }
        Ok(outbox)
    }
    pub(crate) fn lock(&self) -> Result<MutexGuard<'_, Database>, TaskError> {
        self.db.lock().map_err(|_| TaskError::LockPoisoned)
    }
}
/// Maximum number of locations for one work item.
pub const MAX_ITEM_LOCATIONS: u32 = 20;

pub trait TaskStore: Send + Sync {
    fn configure_task(&self, id: &WorkItemId, scheduling: TaskScheduling) -> Result<(), TaskError>;
    fn claim_next_task(&self, req: ClaimTaskRequest) -> Result<Option<ClaimedWorkItem>, TaskError>;
    /// Pending dispatches must be resolved against authoritative host acceptance.
    fn pending_dispatch_intents(
        &self,
        topic: &TopicId,
    ) -> Result<Vec<PendingDispatchIntent>, TaskError>;
    fn mark_dispatched(
        &self,
        item: &WorkItemId,
        drone_id: &str,
        epoch: u64,
    ) -> Result<(), TaskError>;
    fn release_claim(&self, item: &WorkItemId, drone_id: &str, epoch: u64)
    -> Result<(), TaskError>;
    fn renew_lease(
        &self,
        item: &WorkItemId,
        drone_id: &str,
        epoch: u64,
        leased_until_ms: i64,
    ) -> Result<(), TaskError>;
    fn expire_leases(
        &self,
        topic: &TopicId,
        now_ms: i64,
        drain: OutboxDrainToken,
    ) -> Result<Vec<WorkItemId>, TaskError>;
    fn submit_for_review(
        &self,
        item: &WorkItemId,
        drone_id: &str,
        epoch: u64,
        bundle: ValidatedBundle,
    ) -> Result<(), TaskError>;
    fn claim_next_review(
        &self,
        topic: &TopicId,
        reviewer_id: &str,
        lease_until_ms: i64,
    ) -> Result<Option<ReviewClaim>, TaskError>;
    fn record_review_outcome(
        &self,
        item: &WorkItemId,
        epoch: u64,
        reviewer_id: &str,
        verdict: ReviewVerdict,
    ) -> Result<KanbanStatus, TaskError>;
    fn approve_proposed_item(
        &self,
        item: &WorkItemId,
        zones: Vec<String>,
        approval_digest: &str,
    ) -> Result<(), TaskError>;
    fn record_merge_intent(&self, intent: MergeIntentRecord) -> Result<(), TaskError>;
    fn get_merge_intent(&self, topic: &TopicId) -> Result<Option<MergeIntentRecord>, TaskError>;
    /// The caller must hold the topic integration lock and recover landed candidates first.
    fn abort_merge_intent(&self, item: &WorkItemId, epoch: u64) -> Result<(), TaskError>;
    fn reviewed_sha(&self, item: &WorkItemId, epoch: u64) -> Result<String, TaskError>;
    fn record_merge_outcome(
        &self,
        item: &WorkItemId,
        epoch: u64,
        outcome: MergeOutcome,
    ) -> Result<KanbanStatus, TaskError>;
    /// Read the durable integration state for a topic.
    fn integration_state(&self, topic: &TopicId) -> Result<Option<IntegrationState>, TaskError>;
    /// Fence claims immediately after a regression fails, before changing Git refs.
    fn mark_integration_red(&self, topic: &TopicId, pending_sha: &str) -> Result<(), TaskError>;
    /// Clear a red state after the caller has verified the supplied integration tip.
    /// The caller must hold the topic integration lock throughout verification and clearing.
    fn clear_integration_red(&self, topic: &TopicId, verified_tip: &str) -> Result<(), TaskError>;
    fn file_discovered_item(
        &self,
        req: DiscoveredItemRequest,
    ) -> Result<Option<WorkItem>, TaskError>;
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<TaskChange>, TaskError>;
    fn find_topic_item(&self, config: &TopicId) -> Result<Option<WorkItem>, TaskError>;
    fn list_items(&self, status: Option<KanbanStatus>) -> Result<Vec<WorkItem>, TaskError>;
    fn get_item(&self, id: &WorkItemId) -> Result<Option<WorkItem>, TaskError>;
    /// Returns the nearest Topic along the primary-parent chain.
    fn primary_ancestor_topic(&self, id: &WorkItemId) -> Result<Option<WorkItemId>, TaskError>;
    fn list_drone_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError>;
    fn list_note_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError>;
    fn create_topic(&self, config: TopicConfig) -> Result<TopicConfig, TaskError>;
    fn get_topic(&self, id: &TopicId) -> Result<Option<TopicConfig>, TaskError>;
    fn list_topics(&self) -> Result<Vec<TopicConfig>, TaskError>;
    fn get_topic_versioned(&self, id: &TopicId) -> Result<Option<(TopicConfig, u64)>, TaskError>;
    fn update_topic(
        &self,
        config: TopicConfig,
        expected_revision: u64,
    ) -> Result<TopicConfig, TaskError>;
    /// Creates a Topic work item associated with an existing configuration.
    fn create_topic_item(
        &self,
        item: CreateWorkItem,
        config: &TopicId,
    ) -> Result<WorkItem, TaskError>;
    /// Associates an existing Topic work item with a configuration.
    fn set_topic_config(&self, item: &WorkItemId, config: &TopicId) -> Result<(), TaskError>;
    /// Reads the configuration associated with a Topic work item.
    fn get_topic_config(&self, item: &WorkItemId) -> Result<Option<TopicId>, TaskError>;
    /// Changes a work item's title and records the mutation.
    fn retitle_item(
        &self,
        item: &WorkItemId,
        title: &str,
        expected_revision: u64,
    ) -> Result<WorkItem, TaskError>;
    fn create_item(&self, item: CreateWorkItem) -> Result<WorkItem, TaskError>;
    fn move_item(&self, id: &WorkItemId, new_parent: Option<&WorkItemId>) -> Result<(), TaskError>;
    fn add_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError>;
    fn remove_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError>;
    fn set_status(
        &self,
        id: &WorkItemId,
        status: KanbanStatus,
        expected_revision: u64,
    ) -> Result<WorkItem, TaskError>;
    fn board_view(&self, parent: &WorkItemId) -> Result<KanbanBoard, TaskError>;
    fn list_view(&self, parent: &WorkItemId) -> Result<Vec<WorkItem>, TaskError>;
    fn add_comment(
        &self,
        item: &WorkItemId,
        body: &str,
        parent_comment: Option<&CommentId>,
    ) -> Result<Comment, TaskError>;
    fn list_comments(&self, item: &WorkItemId) -> Result<Vec<Comment>, TaskError>;
    fn promote_comment_to_subtask(&self, comment: &CommentId) -> Result<WorkItem, TaskError>;
    fn link_drone(&self, item: &WorkItemId, drone_id: &str) -> Result<(), TaskError>;
    fn link_note(&self, item: &WorkItemId, note_id: &str) -> Result<(), TaskError>;
}
impl TaskStore for SqliteTaskStore {
    fn configure_task(&self, id: &WorkItemId, s: TaskScheduling) -> Result<(), TaskError> {
        autonomous::configure(self, id, s)
    }
    fn claim_next_task(&self, r: ClaimTaskRequest) -> Result<Option<ClaimedWorkItem>, TaskError> {
        autonomous::claim(self, r)
    }
    fn pending_dispatch_intents(
        &self,
        topic: &TopicId,
    ) -> Result<Vec<PendingDispatchIntent>, TaskError> {
        autonomous::pending_dispatch_intents(self, topic)
    }
    fn mark_dispatched(&self, id: &WorkItemId, d: &str, e: u64) -> Result<(), TaskError> {
        autonomous::dispatch(self, id, d, e, false)
    }
    fn release_claim(&self, id: &WorkItemId, d: &str, e: u64) -> Result<(), TaskError> {
        autonomous::dispatch(self, id, d, e, true)
    }
    fn renew_lease(&self, id: &WorkItemId, d: &str, e: u64, u: i64) -> Result<(), TaskError> {
        autonomous::renew(self, id, d, e, u)
    }
    fn expire_leases(
        &self,
        t: &TopicId,
        n: i64,
        d: OutboxDrainToken,
    ) -> Result<Vec<WorkItemId>, TaskError> {
        autonomous::expire(self, t, n, d)
    }
    fn submit_for_review(
        &self,
        id: &WorkItemId,
        d: &str,
        e: u64,
        bundle: ValidatedBundle,
    ) -> Result<(), TaskError> {
        if !bundle.matches(id, e) {
            return Err(TaskError::InvalidInput(
                "bundle proof does not match task lease".into(),
            ));
        }
        autonomous::submit(self, id, d, e, bundle.head_sha())
    }
    fn claim_next_review(
        &self,
        t: &TopicId,
        r: &str,
        u: i64,
    ) -> Result<Option<ReviewClaim>, TaskError> {
        autonomous_review::claim(self, t, r, u)
    }
    fn record_review_outcome(
        &self,
        i: &WorkItemId,
        e: u64,
        r: &str,
        v: ReviewVerdict,
    ) -> Result<KanbanStatus, TaskError> {
        autonomous_review::review(self, i, e, r, v)
    }
    fn approve_proposed_item(
        &self,
        i: &WorkItemId,
        z: Vec<String>,
        d: &str,
    ) -> Result<(), TaskError> {
        autonomous_review::approve(self, i, z, d)
    }
    fn record_merge_intent(&self, i: MergeIntentRecord) -> Result<(), TaskError> {
        autonomous_review::intent(self, i)
    }
    fn get_merge_intent(&self, t: &TopicId) -> Result<Option<MergeIntentRecord>, TaskError> {
        autonomous_review::get_intent(self, t)
    }
    fn abort_merge_intent(&self, i: &WorkItemId, e: u64) -> Result<(), TaskError> {
        autonomous_review::abort(self, i, e)
    }
    fn reviewed_sha(&self, i: &WorkItemId, e: u64) -> Result<String, TaskError> {
        autonomous_review::reviewed_sha(self, i, e)
    }
    fn record_merge_outcome(
        &self,
        id: &WorkItemId,
        e: u64,
        o: MergeOutcome,
    ) -> Result<KanbanStatus, TaskError> {
        autonomous::merge(self, id, e, o)
    }
    fn integration_state(&self, topic: &TopicId) -> Result<Option<IntegrationState>, TaskError> {
        integration_state::read(self, topic)
    }
    fn mark_integration_red(&self, topic: &TopicId, pending_sha: &str) -> Result<(), TaskError> {
        integration_state::mark_red(self, topic, pending_sha)
    }
    fn clear_integration_red(&self, topic: &TopicId, verified_tip: &str) -> Result<(), TaskError> {
        integration_state::clear(self, topic, verified_tip)
    }
    fn file_discovered_item(
        &self,
        r: DiscoveredItemRequest,
    ) -> Result<Option<WorkItem>, TaskError> {
        autonomous::discover(self, r)
    }
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<TaskChange>, TaskError> {
        changes::since(self, seq, limit)
    }
    fn find_topic_item(&self, config: &TopicId) -> Result<Option<WorkItem>, TaskError> {
        tree::find_topic(self.lock()?.connection(), config)
    }
    fn list_items(&self, status: Option<KanbanStatus>) -> Result<Vec<WorkItem>, TaskError> {
        tree::list_items(self, status)
    }
    fn get_item(&self, id: &WorkItemId) -> Result<Option<WorkItem>, TaskError> {
        match tree::fetch(self.lock()?.connection(), id) {
            Ok(item) => Ok(Some(item)),
            Err(TaskError::NotFound) => Ok(None),
            Err(error) => Err(error),
        }
    }
    fn primary_ancestor_topic(&self, id: &WorkItemId) -> Result<Option<WorkItemId>, TaskError> {
        tree::primary_ancestor_topic(self, id)
    }
    fn list_drone_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError> {
        links::list(self, item, "drone")
    }
    fn list_note_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError> {
        links::list(self, item, "note")
    }
    fn create_topic(&self, c: TopicConfig) -> Result<TopicConfig, TaskError> {
        topics::create(self, c)
    }
    fn get_topic(&self, id: &TopicId) -> Result<Option<TopicConfig>, TaskError> {
        topics::get(self, id)
    }
    fn get_topic_versioned(&self, id: &TopicId) -> Result<Option<(TopicConfig, u64)>, TaskError> {
        topics::get_versioned(self, id)
    }
    fn update_topic(
        &self,
        config: TopicConfig,
        expected_revision: u64,
    ) -> Result<TopicConfig, TaskError> {
        topics::update(self, config, expected_revision)
    }
    fn list_topics(&self) -> Result<Vec<TopicConfig>, TaskError> {
        topics::list(self)
    }
    fn create_topic_item(
        &self,
        item: CreateWorkItem,
        config: &TopicId,
    ) -> Result<WorkItem, TaskError> {
        tree::create_topic_item(self, item, config)
    }
    fn set_topic_config(&self, item: &WorkItemId, config: &TopicId) -> Result<(), TaskError> {
        tree::set_topic_config(self, item, config)
    }
    fn get_topic_config(&self, item: &WorkItemId) -> Result<Option<TopicId>, TaskError> {
        tree::get_topic_config(self, item)
    }
    fn retitle_item(
        &self,
        item: &WorkItemId,
        title: &str,
        expected_revision: u64,
    ) -> Result<WorkItem, TaskError> {
        tree::retitle_item(self, item, title, expected_revision)
    }
    fn create_item(&self, item: CreateWorkItem) -> Result<WorkItem, TaskError> {
        tree::create(self, item)
    }
    fn move_item(&self, id: &WorkItemId, parent: Option<&WorkItemId>) -> Result<(), TaskError> {
        tree::move_item(self, id, parent)
    }
    fn add_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError> {
        tree::add_location(self, id, parent)
    }
    fn remove_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError> {
        tree::remove_location(self, id, parent)
    }
    fn set_status(
        &self,
        id: &WorkItemId,
        status: KanbanStatus,
        rev: u64,
    ) -> Result<WorkItem, TaskError> {
        board::set_status(self, id, status, rev)
    }
    fn board_view(&self, parent: &WorkItemId) -> Result<KanbanBoard, TaskError> {
        board::board(self, parent)
    }
    fn list_view(&self, parent: &WorkItemId) -> Result<Vec<WorkItem>, TaskError> {
        board::list(self, parent)
    }
    fn add_comment(
        &self,
        item: &WorkItemId,
        body: &str,
        parent: Option<&CommentId>,
    ) -> Result<Comment, TaskError> {
        comments::add(self, item, body, parent)
    }
    fn list_comments(&self, item: &WorkItemId) -> Result<Vec<Comment>, TaskError> {
        comments::list(self, item)
    }
    fn promote_comment_to_subtask(&self, comment: &CommentId) -> Result<WorkItem, TaskError> {
        comments::promote(self, comment)
    }
    fn link_drone(&self, item: &WorkItemId, id: &str) -> Result<(), TaskError> {
        links::link(self, item, "drone", id)
    }
    fn link_note(&self, item: &WorkItemId, id: &str) -> Result<(), TaskError> {
        links::link(self, item, "note", id)
    }
}
