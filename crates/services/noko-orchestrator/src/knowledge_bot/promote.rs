use noko_knowledge::KnowledgeStore;
use noko_tasks::{CreateWorkItem, KanbanStatus, TaskStore, WorkItemId, WorkItemKind};

use super::{ResearchThreadStore, ThreadError};
use crate::{
    ids::ThreadRef,
    inbox::{Inbox, InboxCommand, Placement, SendInstruction},
};

/// Failure while promoting a research conversation.
#[derive(Debug, thiserror::Error)]
pub enum PromoteError {
    #[error(transparent)]
    Thread(#[from] ThreadError),
    #[error(transparent)]
    Task(#[from] noko_tasks::TaskError),
    #[error(transparent)]
    Inbox(#[from] crate::inbox::InboxError),
    #[error("topic has no board item")]
    TopicNotFound,
}

/// Archive a conversation, add a board item, and queue the hand-back.
pub fn promote(
    threads: &ResearchThreadStore,
    knowledge: &dyn KnowledgeStore,
    tasks: &dyn TaskStore,
    inbox: &Inbox,
    thread: ThreadRef,
    title: &str,
) -> Result<WorkItemId, PromoteError> {
    let metadata = threads.get(thread)?.ok_or(ThreadError::NotFound)?;
    let note = threads.archive_chat_log(thread, knowledge)?;
    let parent = tasks
        .find_topic_item(&metadata.topic)?
        .ok_or(PromoteError::TopicNotFound)?;
    // A retry after linking can recover the original item before resubmitting
    // the idempotent inbox command.
    let mut existing = None;
    for item in tasks.list_items(None)? {
        if item.kind == WorkItemKind::Task
            && item.title == title
            && tasks
                .list_note_links(&item.id)?
                .contains(&note.0.to_string())
        {
            existing = Some(item.id);
            break;
        }
    }
    let item = if let Some(id) = existing {
        id
    } else {
        let item = tasks.create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: title.into(),
            parent: Some(parent.id),
            status: KanbanStatus::Backlog,
        })?;
        tasks.link_note(&item.id, &note.0.to_string())?;
        item.id
    };
    inbox.submit(
        &format!("research-promote:{}:{}", thread, item.0),
        &InboxCommand::Send(SendInstruction {
            text: format!("[board:{}] {}", item.0, title),
            topic: Some(metadata.topic),
            workflow_hint: None,
            after: vec![],
            placement: Placement::Auto,
            detach: false,
            cwd: None,
        }),
    )?;
    Ok(item)
}
