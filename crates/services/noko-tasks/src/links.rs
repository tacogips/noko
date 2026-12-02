use crate::{SqliteTaskStore, TaskError, WorkItemId};
pub(crate) fn link(
    store: &SqliteTaskStore,
    item: &WorkItemId,
    kind: &str,
    target: &str,
) -> Result<(), TaskError> {
    store.lock()?.connection().execute(
        "INSERT OR IGNORE INTO item_links(item_id,link_kind,target_id) VALUES (?1,?2,?3)",
        rusqlite::params![item.0.to_string(), kind, target],
    )?;
    Ok(())
}

pub(crate) fn list(
    store: &SqliteTaskStore,
    item: &WorkItemId,
    kind: &str,
) -> Result<Vec<String>, TaskError> {
    let db = store.lock()?;
    let mut statement = db.connection().prepare(
        "SELECT target_id FROM item_links WHERE item_id=?1 AND link_kind=?2 ORDER BY target_id",
    )?;
    let rows = statement.query_map(rusqlite::params![item.0.to_string(), kind], |row| {
        row.get(0)
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
