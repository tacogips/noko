use crate::{
    KanbanBoard, KanbanLane, KanbanStatus, SqliteTaskStore, TaskError, WorkItem, WorkItemId, tree,
};
use noko_sqlitex::TransactionBehavior;
use rusqlite::params;
pub(crate) fn list(
    store: &SqliteTaskStore,
    parent: &WorkItemId,
) -> Result<Vec<WorkItem>, TaskError> {
    let db = store.lock()?;
    tree::fetch(db.connection(), parent)?;
    let mut stmt = db.connection().prepare("SELECT w.id,w.kind,w.title,w.status,w.revision,w.created_at,w.updated_at FROM work_item_edges e JOIN work_items w ON w.id=e.child_id WHERE e.parent_id=?1 ORDER BY e.position ASC,w.updated_at DESC,w.id ASC")?;
    let rows = stmt.query_map([parent.0.to_string()], tree::decode)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
pub(crate) fn board(
    store: &SqliteTaskStore,
    parent: &WorkItemId,
) -> Result<KanbanBoard, TaskError> {
    let items = list(store, parent)?;
    Ok(KanbanBoard {
        lanes: KanbanStatus::ORDER
            .into_iter()
            .map(|status| KanbanLane {
                status,
                items: items
                    .iter()
                    .filter(|i| i.status == status)
                    .cloned()
                    .collect(),
            })
            .collect(),
    })
}
pub(crate) fn set_status(
    store: &SqliteTaskStore,
    id: &WorkItemId,
    status: KanbanStatus,
    revision: u64,
) -> Result<WorkItem, TaskError> {
    let now = store.clock.now().to_rfc3339();
    store
        .lock()?
        .with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let old = tree::fetch(c, id)?;
            let autonomous: bool = c.query_row(
                "SELECT EXISTS(SELECT 1 FROM autonomous_tasks WHERE item_id=?1)",
                [id.0.to_string()],
                |row| row.get(0),
            )?;
            if old.revision != revision {
                return Err(TaskError::RevisionConflict);
            }
            if autonomous {
                let cancel = status == KanbanStatus::Cancelled
                    && !matches!(old.status, KanbanStatus::Done | KanbanStatus::Cancelled);
                let unblock = old.status == KanbanStatus::Blocked && status == KanbanStatus::Todo;
                if !cancel && !unblock {
                    return Err(TaskError::InvalidInput(
                        "autonomous status requires a fenced transition".into(),
                    ));
                }
                let has_intent: bool = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM merge_intents WHERE item_id=?1)",
                    [id.0.to_string()],
                    |row| row.get(0),
                )?;
                if has_intent {
                    return Err(TaskError::InvalidInput(
                        "pending merge intent must be resolved through the merge integrator".into(),
                    ));
                }
                c.execute(
                    "UPDATE autonomous_tasks SET epoch=epoch+1,drone=NULL,leased_until=NULL,dispatch_state=NULL,attempts=CASE WHEN ?2 THEN 0 ELSE attempts END,merge_failures=CASE WHEN ?2 THEN 0 ELSE merge_failures END WHERE item_id=?1",
                    params![id.0.to_string(), unblock],
                )?;
            }
            c.execute(
                "UPDATE work_items SET status=?1,revision=revision+1,updated_at=?2 WHERE id=?3",
                params![serde_json::to_string(&status)?, now, id.0.to_string()],
            )?;
            tree::fetch(c, id)
        })
}
