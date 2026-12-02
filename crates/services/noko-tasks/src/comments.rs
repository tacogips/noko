use crate::{
    Comment, CommentId, CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, WorkItem,
    WorkItemId, WorkItemKind, tree,
};
use noko_sqlitex::TransactionBehavior;
use rusqlite::{OptionalExtension, params};
use uuid::Uuid;
fn decode(row: &rusqlite::Row<'_>) -> rusqlite::Result<Comment> {
    fn id(s: String, column: usize) -> rusqlite::Result<Uuid> {
        Uuid::parse_str(&s).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(
                column,
                rusqlite::types::Type::Text,
                Box::new(e),
            )
        })
    }
    let parent: Option<String> = row.get(2)?;
    let promoted: Option<String> = row.get(5)?;
    let time: String = row.get(4)?;
    Ok(Comment {
        id: CommentId(id(row.get(0)?, 0)?),
        item_id: WorkItemId(id(row.get(1)?, 1)?),
        parent_comment_id: parent.map(|s| id(s, 2).map(CommentId)).transpose()?,
        body: row.get(3)?,
        created_at: time.parse().map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(4, rusqlite::types::Type::Text, Box::new(e))
        })?,
        promoted_item_id: promoted.map(|s| id(s, 5).map(WorkItemId)).transpose()?,
    })
}
pub(crate) fn add(
    store: &SqliteTaskStore,
    item: &WorkItemId,
    body: &str,
    parent: Option<&CommentId>,
) -> Result<Comment, TaskError> {
    let comment = Comment {
        id: CommentId(Uuid::now_v7()),
        item_id: *item,
        parent_comment_id: parent.copied(),
        body: body.into(),
        created_at: store.clock.now(),
        promoted_item_id: None,
    };
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            tree::fetch(c, item)?;
            if let Some(parent) = parent {
                let parent_item: Option<String> = c
                    .query_row(
                        "SELECT item_id FROM comments WHERE id=?1",
                        [parent.0.to_string()],
                        |r| r.get(0),
                    )
                    .optional()?;
                if parent_item.as_deref() != Some(&item.0.to_string()) {
                    return Err(TaskError::InvalidInput(
                        "parent comment belongs to another item or is absent".into(),
                    ));
                }
            }
            c.execute(
                "INSERT INTO comments VALUES (?1,?2,?3,?4,?5,NULL)",
                params![
                    comment.id.0.to_string(),
                    item.0.to_string(),
                    parent.map(|p| p.0.to_string()),
                    body,
                    comment.created_at.to_rfc3339()
                ],
            )?;
            Ok(comment)
        })
}
pub(crate) fn list(store: &SqliteTaskStore, item: &WorkItemId) -> Result<Vec<Comment>, TaskError> {
    let db = store.lock()?;
    let mut stmt = db.connection().prepare("SELECT id,item_id,parent_comment_id,body,created_at,promoted_item_id FROM comments WHERE item_id=?1 ORDER BY created_at,id")?;
    let rows = stmt.query_map([item.0.to_string()], decode)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
pub(crate) fn promote(store: &SqliteTaskStore, id: &CommentId) -> Result<WorkItem, TaskError> {
    let now = store.clock.now();
    store.lock()?.with_transaction(TransactionBehavior::Immediate, |tx| { let c = tx.connection(); let comment = c.query_row("SELECT id,item_id,parent_comment_id,body,created_at,promoted_item_id FROM comments WHERE id=?1",[id.0.to_string()],decode).optional()?.ok_or(TaskError::NotFound)?; if comment.promoted_item_id.is_some() { return Err(TaskError::AlreadyPromoted); }
        let item = tree::insert(c,CreateWorkItem { kind: WorkItemKind::Task, title: comment.body, status: KanbanStatus::Backlog, parent: Some(comment.item_id) },now)?;
        c.execute("UPDATE comments SET promoted_item_id=?1 WHERE id=?2",params![item.id.0.to_string(),id.0.to_string()])?; Ok(item) })
}
