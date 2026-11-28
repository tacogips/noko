//! Bounds for user-facing web queries.
use noko_session::store::StoreError;

/// Validate a bounded summary page size.
pub fn summary_limit(value: usize) -> Result<usize, StoreError> {
    bounded("summary", value, 200)
}

/// Validate a bounded message page size.
pub fn message_limit(value: usize) -> Result<usize, StoreError> {
    bounded("message", value, 500)
}

fn bounded(field: &'static str, value: usize, max: usize) -> Result<usize, StoreError> {
    if (1..=max).contains(&value) {
        Ok(value)
    } else {
        Err(StoreError::InvalidLimit {
            field,
            value,
            min: 1,
            max,
        })
    }
}

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_startup_identities (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT);
CREATE TRIGGER IF NOT EXISTS workflow_startup_identity_insert AFTER INSERT ON workflow_runtime_snapshots BEGIN
  INSERT INTO workflow_startup_identities VALUES (NEW.session_id, NEW.root_session_id, NEW.parent_session_id) ON CONFLICT(session_id) DO UPDATE SET root_session_id=excluded.root_session_id,parent_session_id=excluded.parent_session_id;
END;
CREATE TRIGGER IF NOT EXISTS workflow_startup_identity_update AFTER UPDATE ON workflow_runtime_snapshots BEGIN
  INSERT INTO workflow_startup_identities VALUES (NEW.session_id, NEW.root_session_id, NEW.parent_session_id) ON CONFLICT(session_id) DO UPDATE SET root_session_id=excluded.root_session_id,parent_session_id=excluded.parent_session_id;
END;
CREATE TRIGGER IF NOT EXISTS workflow_startup_identity_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN
  DELETE FROM workflow_startup_identities WHERE session_id=OLD.session_id;
END;
INSERT OR IGNORE INTO workflow_startup_identities SELECT session_id,root_session_id,parent_session_id FROM workflow_runtime_snapshots;
";

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}
/// Session identity fields required on startup.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartupIdentity {
    pub session_id: String,
    pub root_session_id: String,
    pub parent_session_id: Option<String>,
}
/// Look up startup identity using the projection's primary-key index.
pub fn startup_identity(
    tx: &crate::tx::Tx<'_>,
    id: &noko_session::model::SessionId,
) -> Result<Option<StartupIdentity>, StoreError> {
    use rusqlite::OptionalExtension;
    tx.connection().query_row("SELECT session_id,root_session_id,parent_session_id FROM workflow_startup_identities WHERE session_id=?1", [id.as_str()], |r| Ok(StartupIdentity {session_id:r.get(0)?,root_session_id:r.get(1)?,parent_session_id:r.get(2)?})).optional().map_err(backend)
}
/// Return at most 200 ordered session identities.
pub fn summaries(tx: &crate::tx::Tx<'_>, limit: usize) -> Result<Vec<StartupIdentity>, StoreError> {
    let limit = summary_limit(limit)?;
    let mut stmt = tx.connection().prepare("SELECT session_id,root_session_id,parent_session_id FROM workflow_startup_identities ORDER BY session_id LIMIT ?1").map_err(backend)?;
    let rows = stmt
        .query_map([limit as i64], |r| {
            Ok(StartupIdentity {
                session_id: r.get(0)?,
                root_session_id: r.get(1)?,
                parent_session_id: r.get(2)?,
            })
        })
        .map_err(backend)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(backend)
}
/// Return a bounded prefix of a session's ordered messages.
pub fn messages(
    tx: &crate::tx::Tx<'_>,
    id: &noko_session::model::SessionId,
    limit: usize,
) -> Result<Vec<noko_session::model::WorkflowMessage>, StoreError> {
    let limit = message_limit(limit)?;
    let mut messages = crate::session::load(tx, id)?.messages;
    messages.sort_by_key(|m| m.created_order);
    messages.truncate(limit);
    Ok(messages)
}
