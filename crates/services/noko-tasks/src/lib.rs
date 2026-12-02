//! Synchronous task, hierarchy, and board storage.
mod board;
mod changes;
mod comments;
mod error;
mod links;
mod model;
mod schema;
mod topics;
mod tree;
pub use error::TaskError;
pub use model::*;
use noko_clock::Clock;
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use std::{
    path::Path,
    sync::{Arc, Mutex, MutexGuard},
};
pub use topics::*;

pub struct SqliteTaskStore {
    db: Mutex<Database>,
    clock: Arc<dyn Clock>,
}
impl SqliteTaskStore {
    pub fn open(path: &Path, clock: Arc<dyn Clock>) -> Result<Self, TaskError> {
        let options = SqliteOptions {
            max_supported_version: Some(3),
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
        Ok(Self {
            db: Mutex::new(db),
            clock,
        })
    }
    pub(crate) fn lock(&self) -> Result<MutexGuard<'_, Database>, TaskError> {
        self.db.lock().map_err(|_| TaskError::LockPoisoned)
    }
}
pub trait TaskStore: Send + Sync {
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<TaskChange>, TaskError>;
    fn get_item(&self, id: &WorkItemId) -> Result<Option<WorkItem>, TaskError>;
    /// Returns the nearest Topic along the primary-parent chain.
    fn primary_ancestor_topic(&self, id: &WorkItemId) -> Result<Option<WorkItemId>, TaskError>;
    fn list_drone_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError>;
    fn list_note_links(&self, item: &WorkItemId) -> Result<Vec<String>, TaskError>;
    fn create_topic(&self, config: TopicConfig) -> Result<TopicConfig, TaskError>;
    fn get_topic(&self, id: &TopicId) -> Result<Option<TopicConfig>, TaskError>;
    fn list_topics(&self) -> Result<Vec<TopicConfig>, TaskError>;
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
    fn retitle_item(&self, item: &WorkItemId, title: &str) -> Result<WorkItem, TaskError>;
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
    fn changes_since(&self, seq: u64, limit: usize) -> Result<Vec<TaskChange>, TaskError> {
        changes::since(self, seq, limit)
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
    fn retitle_item(&self, item: &WorkItemId, title: &str) -> Result<WorkItem, TaskError> {
        tree::retitle_item(self, item, title)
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
