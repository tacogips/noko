//! Workflow-scoped loop baseline persistence.
use crate::Tx;
use crate::error::backend;
use noko_session::StoreError;
use noko_sqlitex::turso::params;
use noko_sqlitex::turso::{Connection, OptionalExtension};

/// Create the baseline table and transfer the legacy singleton without losing it.
pub(crate) fn migrate(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch("CREATE TABLE IF NOT EXISTS workflow_loop_baselines (workflow_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, note TEXT)").map_err(backend)?;
    let legacy: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='cli_loop_baseline')", [], |row| row.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
    if legacy {
        let count: i64 = conn
            .query_row("SELECT count(*) FROM cli_loop_baseline", [], |row| {
                row.get(0)
            })
            .map_err(backend)?;
        let moved = conn.execute("INSERT OR IGNORE INTO workflow_loop_baselines(workflow_id,session_id,note) SELECT json_extract(s.header_json,'$.workflowId'), b.session_id, b.note FROM cli_loop_baseline b JOIN workflow_runtime_snapshots s ON s.session_id=b.session_id WHERE json_extract(s.header_json,'$.workflowId') IS NOT NULL", []).map_err(backend)?;
        if count > 0 && moved == 0 {
            return Err(StoreError::Backend(
                "cannot migrate legacy loop baseline: session or workflow is missing".into(),
            ));
        }
        conn.execute_batch("DROP TABLE cli_loop_baseline")
            .map_err(backend)?;
    }
    Ok(())
}

/// Read a workflow's baseline session and optional note.
pub fn get(tx: &Tx<'_>, workflow_id: &str) -> Result<Option<(String, Option<String>)>, StoreError> {
    tx.connection()
        .query_row(
            "SELECT session_id,note FROM workflow_loop_baselines WHERE workflow_id=?1",
            params![workflow_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(backend)
}

/// Insert or replace a workflow's baseline.
pub fn set(
    tx: &Tx<'_>,
    workflow_id: &str,
    session_id: &str,
    note: Option<&str>,
) -> Result<(), StoreError> {
    tx.connection().execute("INSERT INTO workflow_loop_baselines(workflow_id,session_id,note) VALUES (?1,?2,?3) ON CONFLICT(workflow_id) DO UPDATE SET session_id=excluded.session_id,note=excluded.note", params![workflow_id,session_id,note]).map_err(backend)?;
    Ok(())
}

/// Remove a workflow's baseline.
pub fn clear(tx: &Tx<'_>, workflow_id: &str) -> Result<(), StoreError> {
    tx.connection()
        .execute(
            "DELETE FROM workflow_loop_baselines WHERE workflow_id=?1",
            params![workflow_id],
        )
        .map_err(backend)?;
    Ok(())
}

/// List baselines in deterministic workflow order.
pub fn list(tx: &Tx<'_>) -> Result<Vec<(String, String, Option<String>)>, StoreError> {
    let mut stmt = tx
        .connection()
        .prepare(
            "SELECT workflow_id,session_id,note FROM workflow_loop_baselines ORDER BY workflow_id",
        )
        .map_err(backend)?;
    let rows = stmt
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .map_err(backend)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(backend)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn migrates_legacy_and_scopes_baselines() {
        let mut conn = crate::test_db::TestDb::open_in_memory().unwrap();
        conn.execute_batch("CREATE TABLE workflow_runtime_snapshots(session_id TEXT PRIMARY KEY, header_json TEXT NOT NULL); INSERT INTO workflow_runtime_snapshots VALUES('s1','{\"workflowId\":\"wf1\"}'); CREATE TABLE cli_loop_baseline(id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, note TEXT); INSERT INTO cli_loop_baseline VALUES(1,'s1','original');").unwrap();
        migrate(&conn).unwrap();
        let transaction = conn.transaction().unwrap();
        let tx = Tx::new(&transaction);
        assert_eq!(
            get(&tx, "wf1").unwrap(),
            Some(("s1".into(), Some("original".into())))
        );
        set(&tx, "wf2", "s2", None).unwrap();
        clear(&tx, "wf1").unwrap();
        assert_eq!(get(&tx, "wf1").unwrap(), None);
        assert_eq!(get(&tx, "wf2").unwrap(), Some(("s2".into(), None)));
    }

    #[test]
    fn refuses_to_discard_unresolvable_legacy_baseline() {
        let conn = crate::test_db::TestDb::open_in_memory().unwrap();
        conn.execute_batch("CREATE TABLE workflow_runtime_snapshots(session_id TEXT PRIMARY KEY, header_json TEXT NOT NULL); CREATE TABLE cli_loop_baseline(id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, note TEXT); INSERT INTO cli_loop_baseline VALUES(1,'missing',NULL);").unwrap();
        assert!(migrate(&conn).is_err());
        let count: i64 = conn
            .query_row("SELECT count(*) FROM cli_loop_baseline", [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(count, 1);
    }
}
