//! Durable tombstone fences for live and legacy SQLite schemas.
use noko_sqlitex::turso::{Connection, SqlitexError};

type Result<T> = std::result::Result<T, SqlitexError>;
use std::collections::BTreeSet;

/// Create the tombstones used by retention and execution admission.
pub fn ensure_session_retention_tables(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS session_retention_tombstones (
            session_id TEXT PRIMARY KEY, workflow_id TEXT NOT NULL, root_id TEXT NOT NULL,
            pruned_at TEXT NOT NULL, artifact_root TEXT NOT NULL, memory_root TEXT NOT NULL,
            payload_bytes INTEGER NOT NULL, cleanup_pending INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS session_message_retention_tombstones (
            session_id TEXT PRIMARY KEY, pruned_at TEXT NOT NULL,
            workflow_id TEXT NOT NULL DEFAULT '', message_bytes INTEGER NOT NULL DEFAULT 0
        );",
    )?;
    let cols = columns(conn, "session_message_retention_tombstones")?;
    if !cols.contains("workflow_id") {
        conn.execute_batch("ALTER TABLE session_message_retention_tombstones ADD COLUMN workflow_id TEXT NOT NULL DEFAULT ''")?;
    }
    if !cols.contains("message_bytes") {
        conn.execute_batch("ALTER TABLE session_message_retention_tombstones ADD COLUMN message_bytes INTEGER NOT NULL DEFAULT 0")?;
    }
    Ok(())
}

fn columns(conn: &Connection, table: &str) -> Result<BTreeSet<String>> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let rows = stmt.query_map([], |row| row.get::<_, String>(1))?;
    rows.collect()
}

/// Install permanent write fences for every supported table and schema generation.
pub fn ensure_session_retention_triggers(conn: &Connection) -> Result<()> {
    ensure_session_retention_tables(conn)?;
    for table in [
        "workflow_runtime_snapshots",
        "cli_workflow_sessions",
        "workflow_messages",
        "workflow_message_payload_index",
        "workflow_runtime_executions",
        "workflow_runtime_payloads",
        "workflow_runtime_payload_refs",
        "workflow_nested_invocations",
    ] {
        let cols = columns(conn, table)?;
        if cols.is_empty() {
            continue;
        }
        let names: &[&str] = match table {
            "workflow_runtime_snapshots" => &[
                "session_id",
                "workflow_execution_id",
                "root_session_id",
                "parent_session_id",
            ],
            "workflow_runtime_executions" => {
                &["session_id", "workflow_execution_id", "root_session_id"]
            }
            "workflow_nested_invocations" => &["parent_session_id", "child_session_id"],
            "cli_workflow_sessions" => &["session_id"],
            "workflow_messages" | "workflow_message_payload_index" => &["workflow_execution_id"],
            _ => &["root_session_id"],
        };
        let mut refs: Vec<String> = names
            .iter()
            .filter(|n| cols.contains(**n))
            .map(|n| {
                if table == "workflow_runtime_snapshots" && *n == "parent_session_id" {
                    "(NEW.parent_session_id IS NOT NULL AND session_id = NEW.parent_session_id)"
                        .to_owned()
                } else {
                    format!("session_id = NEW.{n}")
                }
            })
            .collect();
        if table == "workflow_nested_invocations"
            && refs.is_empty()
            && cols.contains("reservation_json")
        {
            refs.push(
                "session_id = json_extract(NEW.reservation_json, '$.parentSessionId')".into(),
            );
            refs.push("session_id = json_extract(NEW.reservation_json, '$.childSnapshot.session.sessionId')".into());
        }
        if !refs.is_empty() {
            install(
                conn,
                table,
                "session",
                "session_retention_tombstones",
                &refs.join(" OR "),
                "session payloads expired under terminal retention",
            )?;
        }
        if matches!(
            table,
            "workflow_messages" | "workflow_message_payload_index"
        ) && cols.contains("workflow_execution_id")
        {
            install(
                conn,
                table,
                "message",
                "session_message_retention_tombstones",
                "session_id = NEW.workflow_execution_id",
                "workflow messages expired under retention",
            )?;
        }
    }
    Ok(())
}

fn install(
    conn: &Connection,
    table: &str,
    class: &str,
    tombstones: &str,
    predicate: &str,
    message: &str,
) -> Result<()> {
    for operation in ["INSERT", "UPDATE"] {
        let name = format!(
            "noko_retention_{class}_{table}_{}",
            operation.to_lowercase()
        );
        conn.execute_batch(&format!("DROP TRIGGER IF EXISTS {name}; CREATE TRIGGER {name} BEFORE {operation} ON {table} WHEN EXISTS (SELECT 1 FROM {tombstones} WHERE {predicate}) BEGIN SELECT RAISE(ABORT, '{message}'); END;"))?;
    }
    Ok(())
}
