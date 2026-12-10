use crate::{SqliteTaskStore, TaskError, TopicId};
use rusqlite::{OptionalExtension, params};

/// Durable verification and promotion state for an integration branch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IntegrationState {
    pub red: bool,
    pub last_green_sha: Option<String>,
    pub pending_sha: Option<String>,
}

pub(crate) fn read(
    store: &SqliteTaskStore,
    topic: &TopicId,
) -> Result<Option<IntegrationState>, TaskError> {
    Ok(store
        .lock()?
        .connection()
        .query_row(
            "SELECT red,last_green_sha,pending_sha FROM integration_state WHERE topic=?1",
            [topic.as_str()],
            |row| {
                Ok(IntegrationState {
                    red: row.get(0)?,
                    last_green_sha: row.get(1)?,
                    pending_sha: row.get(2)?,
                })
            },
        )
        .optional()?)
}

pub(crate) fn clear(
    store: &SqliteTaskStore,
    topic: &TopicId,
    verified_tip: &str,
) -> Result<(), TaskError> {
    if verified_tip.is_empty() {
        return Err(TaskError::InvalidInput(
            "empty verified integration tip".into(),
        ));
    }
    let changed = store.lock()?.connection().execute(
        "UPDATE integration_state SET red=0,last_green_sha=?2 WHERE topic=?1 AND red=1 AND pending_sha IS NULL",
        params![topic.as_str(), verified_tip],
    )?;
    if changed != 1 {
        return Err(TaskError::InvalidInput(
            "integration is not recoverable from red".into(),
        ));
    }
    Ok(())
}

pub(crate) fn mark_red(
    store: &SqliteTaskStore,
    topic: &TopicId,
    pending_sha: &str,
) -> Result<(), TaskError> {
    let changed = store.lock()?.connection().execute(
        "UPDATE integration_state SET red=1 WHERE topic=?1 AND pending_sha=?2",
        params![topic.as_str(), pending_sha],
    )?;
    if changed != 1 {
        return Err(TaskError::InvalidInput(
            "integration verification changed".into(),
        ));
    }
    Ok(())
}
