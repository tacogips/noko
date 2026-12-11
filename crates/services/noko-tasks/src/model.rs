use noko_clock::InstantUtc;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WorkItemId(pub Uuid);
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CommentId(pub Uuid);
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WorkItemKind {
    Topic,
    Folder,
    Project,
    Task,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum KanbanStatus {
    Proposed,
    Backlog,
    Todo,
    InProgress,
    WaitingUser,
    PendingReview,
    ApprovedForMerge,
    VerifyingIntegration,
    Blocked,
    Done,
    Cancelled,
}
impl KanbanStatus {
    pub const ORDER: [Self; 11] = [
        Self::Proposed,
        Self::Backlog,
        Self::Todo,
        Self::InProgress,
        Self::WaitingUser,
        Self::PendingReview,
        Self::ApprovedForMerge,
        Self::VerifyingIntegration,
        Self::Blocked,
        Self::Done,
        Self::Cancelled,
    ];
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkItem {
    pub id: WorkItemId,
    pub kind: WorkItemKind,
    pub title: String,
    pub status: KanbanStatus,
    pub revision: u64,
    pub created_at: InstantUtc,
    pub updated_at: InstantUtc,
}
#[derive(Debug, Clone)]
pub struct CreateWorkItem {
    pub kind: WorkItemKind,
    pub title: String,
    pub parent: Option<WorkItemId>,
    pub status: KanbanStatus,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KanbanLane {
    pub status: KanbanStatus,
    pub items: Vec<WorkItem>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KanbanBoard {
    pub lanes: Vec<KanbanLane>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Comment {
    pub id: CommentId,
    pub item_id: WorkItemId,
    pub parent_comment_id: Option<CommentId>,
    pub body: String,
    pub created_at: InstantUtc,
    pub promoted_item_id: Option<WorkItemId>,
}

/// A durable, monotonically ordered task-store mutation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaskChange {
    pub seq: u64,
    pub entity_kind: String,
    pub entity_id: String,
    pub op: String,
}
