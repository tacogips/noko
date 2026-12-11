//! Read authenticated Riela generation-13 execution payload graphs.

use noko_memory::digest::sha256_hex;
use noko_session::{
    model::StepExecution,
    riela_execution::{expand_payload_refs, from_expanded_riela},
    store::StoreError,
};
use rusqlite::{Connection, params};
use serde_json::Value;
use std::collections::HashMap;

fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Read and validate a session's execution records from a Riela 0.3.13 store.
///
/// This does not migrate the store or make a resume decision. Digests are
/// checked against SQLite's JSON text representation before references are
/// expanded. References are scoped to the session's root.
pub fn read_gen13_executions(
    conn: &Connection,
    session_id: &str,
    root_session_id: &str,
) -> Result<Vec<StepExecution>, StoreError> {
    let mut payloads = HashMap::new();
    let mut stmt = conn
        .prepare(
            "SELECT digest,json(bytes),byte_count FROM workflow_runtime_payloads WHERE root_session_id=?1",
        )
        .map_err(backend)?;
    let mut rows = stmt.query([root_session_id]).map_err(backend)?;
    while let Some(row) = rows.next().map_err(backend)? {
        let digest: String = row.get(0).map_err(backend)?;
        let json: String = row.get(1).map_err(backend)?;
        let byte_count: i64 = row.get(2).map_err(backend)?;
        if usize::try_from(byte_count).ok() != Some(json.len())
            || sha256_hex(json.as_bytes()) != digest
        {
            return Err(StoreError::DigestMismatch);
        }
        let value: Value = serde_json::from_str(&json).map_err(backend)?;
        if payloads.insert(digest, value).is_some() {
            return Err(StoreError::DigestMismatch);
        }
    }
    let mut stmt = conn.prepare("SELECT ordinal,root_session_id,payload_digest,execution_id FROM workflow_runtime_executions WHERE workflow_execution_id=?1 ORDER BY ordinal").map_err(backend)?;
    let mut rows = stmt.query(params![session_id]).map_err(backend)?;
    let mut result = Vec::new();
    while let Some(row) = rows.next().map_err(backend)? {
        let ordinal: i64 = row.get(0).map_err(backend)?;
        let root: String = row.get(1).map_err(backend)?;
        let digest: String = row.get(2).map_err(backend)?;
        let execution_id: String = row.get(3).map_err(backend)?;
        if ordinal != result.len() as i64 || root != root_session_id {
            return Err(StoreError::DigestMismatch);
        }
        let value = payloads.get(&digest).ok_or(StoreError::DigestMismatch)?;
        let expanded =
            expand_payload_refs(value, &|key| payloads.get(key).cloned()).map_err(backend)?;
        let execution = from_expanded_riela(&expanded).map_err(backend)?;
        if execution.execution_id.as_str() != execution_id {
            return Err(StoreError::DigestMismatch);
        }
        result.push(execution);
    }
    Ok(result)
}

pub(super) fn is_gen13(conn: &Connection) -> Result<bool, StoreError> {
    for (table, column) in [
        ("workflow_runtime_snapshots", "workflow_execution_id"),
        ("workflow_runtime_executions", "payload_digest"),
        ("workflow_runtime_payloads", "bytes"),
    ] {
        let found: bool = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM pragma_table_info(?1) WHERE name=?2)",
                params![table, column],
                |row| row.get(0),
            )
            .map_err(backend)?;
        if !found {
            return Ok(false);
        }
    }
    Ok(true)
}

pub(super) fn snapshots(
    conn: &Connection,
) -> Result<Vec<noko_session::model::SessionSnapshot>, StoreError> {
    let mut stmt = conn.prepare("SELECT workflow_execution_id,root_session_id,json(session_json) FROM workflow_runtime_snapshots ORDER BY workflow_execution_id").map_err(backend)?;
    let rows = stmt
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
            ))
        })
        .map_err(backend)?;
    let mut snapshots = Vec::new();
    for row in rows {
        let (id, root, raw) = row.map_err(backend)?;
        let source: Value = serde_json::from_str(&raw).map_err(backend)?;
        let executions = read_gen13_executions(conn, &id, &root)?;
        let mut messages = Vec::new();
        let mut message_stmt = conn.prepare("SELECT communication_id,from_step_id,to_step_id,source_step_execution_id,lifecycle_status,delivery_kind,json(payload_json),created_order,created_at,routing_scope,transition_condition,json(artifact_refs_json) FROM workflow_messages WHERE workflow_execution_id=?1 ORDER BY created_order").map_err(backend)?;
        let mut rows = message_stmt.query([&id]).map_err(backend)?;
        while let Some(row) = rows.next().map_err(backend)? {
            let routing: String = row.get(9).map_err(backend)?;
            let artifacts: String = row.get(11).map_err(backend)?;
            if routing != "workflow"
                || serde_json::from_str::<Value>(&artifacts).map_err(backend)?
                    != serde_json::json!([])
            {
                return Err(StoreError::Backend(
                    "unsupported Riela message routing or artifacts".into(),
                ));
            }
            let payload: String = row.get(6).map_err(backend)?;
            messages.push(serde_json::json!({"communicationId": row.get::<_, String>(0).map_err(backend)?, "fromStepId": row.get::<_, String>(1).map_err(backend)?, "toStepId": row.get::<_, String>(2).map_err(backend)?, "sourceStepExecutionId": row.get::<_, String>(3).map_err(backend)?, "lifecycleStatus": row.get::<_, String>(4).map_err(backend)?, "deliveryKind": row.get::<_, String>(5).map_err(backend)?, "payload": serde_json::from_str::<Value>(&payload).map_err(backend)?, "createdOrder": row.get::<_, i64>(7).map_err(backend)?, "createdAt": row.get::<_, String>(8).map_err(backend)?, "transitionCondition": row.get::<_, Option<String>>(10).map_err(backend)?}));
        }
        let cli_record: String = conn
            .query_row(
                "SELECT json(record_json) FROM cli_workflow_sessions WHERE session_id=?1",
                [&id],
                |row| row.get(0),
            )
            .map_err(backend)?;
        let cli: Value = serde_json::from_str(&cli_record).map_err(backend)?;
        let variables = match cli.get("runtimeVariables") {
            None | Some(Value::Null) => serde_json::json!({}),
            Some(value @ Value::Object(_)) => value.clone(),
            Some(_) => {
                return Err(StoreError::Backend(
                    "invalid Riela runtime variables".into(),
                ));
            }
        };
        let translated = serde_json::json!({"sessionId": id, "rootSessionId": root, "parentSessionId": source.get("parentSessionId"), "workflowId": source.get("workflowId"), "status": source.get("status"), "failureKind": null, "currentStepId": source.get("currentStepId"), "createdAt": source.get("createdAt"), "updatedAt": source.get("updatedAt"), "executions": executions, "messages": messages, "variables": variables, "recoveryLineage": null, "metadata": {"rielaSession": source}});
        snapshots.push(serde_json::from_value(translated).map_err(backend)?);
    }
    Ok(snapshots)
}

pub(super) fn archive(conn: &Connection) -> Result<(), StoreError> {
    let mut stmt = conn.prepare("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name").map_err(backend)?;
    let names = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(backend)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(backend)?;
    drop(stmt);
    for name in names {
        let quoted = name.replace('"', "\"\"");
        conn.execute_batch(&format!(
            "ALTER TABLE \"{quoted}\" RENAME TO \"riela_gen13_{quoted}\""
        ))
        .map_err(backend)?;
    }
    // Explicit schema objects retain their names after ALTER TABLE. Save their
    // definitions and remove them so they cannot shadow Noko's indexes/triggers.
    let mut stmt = conn.prepare("SELECT type,name,sql FROM sqlite_schema WHERE type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type,name").map_err(backend)?;
    let objects = stmt
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
            ))
        })
        .map_err(backend)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(backend)?;
    drop(stmt);
    conn.execute_batch("CREATE TABLE riela_gen13_schema_objects (kind TEXT NOT NULL, name TEXT NOT NULL, sql TEXT NOT NULL, PRIMARY KEY(kind,name))").map_err(backend)?;
    for (kind, name, sql) in objects {
        conn.execute(
            "INSERT INTO riela_gen13_schema_objects VALUES (?1,?2,?3)",
            params![kind, name, sql],
        )
        .map_err(backend)?;
        let quoted = name.replace('"', "\"\"");
        let keyword = if kind == "index" { "INDEX" } else { "TRIGGER" };
        conn.execute_batch(&format!("DROP {keyword} \"{quoted}\""))
            .map_err(backend)?;
    }
    Ok(())
}
