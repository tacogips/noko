use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;
use ring::digest::{Context, SHA256};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaskStatus {
    pub task_id: String,
    pub state: String,
    pub owner: Option<String>,
    pub version: i64,
}

pub fn init_status_schema_tx(tx: &mut Tx<'_>) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_provider_cursors (
        provider TEXT PRIMARY KEY, cursor TEXT NOT NULL
    ); CREATE TABLE IF NOT EXISTS specialist_continuations (
        id TEXT PRIMARY KEY, task_id TEXT NOT NULL, payload TEXT NOT NULL
    );",
    )
}

pub fn recent_tasks_tx(
    tx: &Tx<'_>,
    principal: &str,
    task_id: Option<&str>,
) -> Result<Vec<TaskStatus>, noko_sqlitex::turso::SqlitexError> {
    let mut stmt = tx.connection().prepare("SELECT task_id,state,owner,version FROM specialist_tasks
        WHERE principal=?1 AND (?2 IS NULL OR task_id=?2) ORDER BY created_at DESC,task_id DESC LIMIT 20")?;
    stmt.query_map(params![principal, task_id], |r| {
        Ok(TaskStatus {
            task_id: r.get(0)?,
            state: r.get(1)?,
            owner: r.get(2)?,
            version: r.get(3)?,
        })
    })?
    .collect()
}

#[must_use]
pub fn deterministic_id(parts: &[&str]) -> String {
    let mut context = Context::new(&SHA256);
    for part in parts {
        context.update(&(part.len() as u64).to_be_bytes());
        context.update(part.as_bytes());
    }
    context
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn set_cursor_tx(
    tx: &mut Tx<'_>,
    provider: &str,
    cursor: &str,
) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute(
        "INSERT INTO specialist_provider_cursors(provider,cursor) VALUES(?1,?2)
        ON CONFLICT(provider) DO UPDATE SET cursor=excluded.cursor",
        params![provider, cursor],
    )?;
    Ok(())
}

pub fn get_cursor_tx(
    tx: &Tx<'_>,
    provider: &str,
) -> Result<Option<String>, noko_sqlitex::turso::SqlitexError> {
    tx.connection()
        .query_row(
            "SELECT cursor FROM specialist_provider_cursors WHERE provider=?1",
            params![provider],
            |r| r.get(0),
        )
        .optional()
}

pub fn enqueue_continuation_tx(
    tx: &mut Tx<'_>,
    id: &str,
    task_id: &str,
    payload: &str,
) -> Result<bool, crate::store::SpecialistError> {
    let existing: Option<(String, String)> = tx
        .connection()
        .query_row(
            "SELECT task_id,payload FROM specialist_continuations WHERE id=?1",
            params![id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    if let Some((old_task, old_payload)) = existing {
        return if old_task == task_id && old_payload == payload {
            Ok(false)
        } else {
            Err(crate::store::SpecialistError::Conflict(
                "continuation differs from prior request".into(),
            ))
        };
    }
    tx.connection().execute(
        "INSERT INTO specialist_continuations(id,task_id,payload) VALUES(?1,?2,?3)",
        params![id, task_id, payload],
    )?;
    Ok(true)
}
