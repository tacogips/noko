use crate::{SqliteTaskStore, TaskChange, TaskError};

pub(crate) fn since(
    store: &SqliteTaskStore,
    seq: u64,
    limit: usize,
) -> Result<Vec<TaskChange>, TaskError> {
    let db = store.lock()?;
    let mut statement = db.connection().prepare("SELECT seq, entity_kind, entity_id, op FROM change_log WHERE seq > ?1 ORDER BY seq LIMIT ?2")?;
    let rows = statement.query_map(
        rusqlite::params![
            i64::try_from(seq).unwrap_or(i64::MAX),
            i64::try_from(limit).unwrap_or(i64::MAX)
        ],
        |row| {
            let value: i64 = row.get(0)?;
            Ok(TaskChange {
                seq: u64::try_from(value)
                    .map_err(|_| rusqlite::Error::IntegralValueOutOfRange(0, value))?,
                entity_kind: row.get(1)?,
                entity_id: row.get(2)?,
                op: row.get(3)?,
            })
        },
    )?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}
