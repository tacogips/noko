use noko_retention::{
    artifacts::SessionArtifacts,
    executor::{RecoveryError, SecondaryCleanup},
    executor_family::{
        BotRuntimeRowDeleter, FamilyExecutionError, RetentionFaultHook, RetentionFaultPoint,
        SessionFamilyDeleter, TaskStateReader,
    },
    family::{Family, SessionMetadata, SessionStatus},
};
use noko_session::{SessionId, SessionSnapshot};
use noko_sqlitex::turso::params;
use noko_store_sqlite::Connection;
use std::path::PathBuf;
pub(super) struct Adapter {
    pub(super) artifacts: SessionArtifacts,
    pub(super) memory: PathBuf,
}
impl TaskStateReader for Adapter {
    fn sessions(&self, conn: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let attempt_has_state: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('work_attempts') WHERE name='state')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )?;
        let mut stmt = conn
            .prepare("SELECT header_json, length(header_json) FROM workflow_runtime_snapshots")?;
        let rows = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })?;
        let mut result = Vec::new();
        for row in rows {
            let (header, size) = row?;
            let snapshot: SessionSnapshot = serde_json::from_str(&header)
                .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
            let id = snapshot.session_id.as_str();
            let payload_bytes: i64 = conn.query_row("SELECT COALESCE(sum(length(p.payload)),0) FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1", params![id], |r| r.get(0))?;
            let active_lease: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase != 'released')", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let active_task = has_active_task(conn, id, attempt_has_state)?;
            let pending_handover: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND pending_handover != 0)", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let pinned: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM definition_pins WHERE session_id=?1) OR EXISTS(SELECT 1 FROM workflow_loop_baselines WHERE session_id=?1)", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let status = match snapshot.status {
                noko_session::SessionStatus::Created => SessionStatus::Created,
                noko_session::SessionStatus::Running => SessionStatus::Running,
                noko_session::SessionStatus::Suspended => SessionStatus::Suspended,
                noko_session::SessionStatus::Completed => SessionStatus::Completed,
                noko_session::SessionStatus::Failed => SessionStatus::Failed,
                noko_session::SessionStatus::Cancelled => SessionStatus::Cancelled,
            };
            let message_bytes: i64 = if conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflow_messages')", [], |r| r.get::<_, i64>(0).map(|v| v != 0))? {
                conn.query_row("SELECT COALESCE(sum(length(CAST(payload_json AS BLOB)) + length(CAST(artifact_refs_json AS BLOB))),0) FROM workflow_messages WHERE workflow_execution_id=?1", params![id], |r| r.get(0))?
            } else { 0 };
            result.push(SessionMetadata {
                session_id: id.to_owned(),
                workflow_id: snapshot.workflow_id.to_string(),
                root_id: snapshot.root_session_id.to_string(),
                parent_id: snapshot.parent_session_id.map(|v| v.to_string()),
                statuses: vec![status],
                updated_at: Some(snapshot.updated_at.timestamp()),
                result_bytes: u64::try_from(size.saturating_add(payload_bytes))
                    .map_err(|_| FamilyExecutionError::InvalidBytes)?,
                message_bytes: u64::try_from(message_bytes)
                    .map_err(|_| FamilyExecutionError::InvalidBytes)?,
                active_lease,
                active_task,
                pending_handover,
                pins: if pinned {
                    vec!["definition or baseline".into()]
                } else {
                    vec![]
                },
            });
        }
        Ok(result)
    }
}
fn has_active_task(
    conn: &Connection,
    session_id: &str,
    has_state: bool,
) -> Result<bool, FamilyExecutionError> {
    let query = if has_state {
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1 AND (state IS NULL OR state NOT IN ('terminal','reconciled')))"
    } else {
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)"
    };
    Ok(conn.query_row(query, params![session_id], |row| {
        row.get::<_, i64>(0).map(|v| v != 0)
    })?)
}
impl BotRuntimeRowDeleter for Adapter {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapter {
    fn delete_family_tx(
        &self,
        conn: &Connection,
        family: &Family,
    ) -> Result<(), FamilyExecutionError> {
        let tx = noko_store_sqlite::Tx::from_connection(conn)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        let ids = family
            .members
            .iter()
            .map(|member| SessionId::new(member.session_id.clone()))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        noko_store_sqlite::payload::delete_family(&tx, &ids)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        for member in &family.members {
            for table in ["workflow_message_payload_index", "workflow_messages"] {
                let exists: bool = conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
                    params![table],
                    |r| r.get::<_, i64>(0).map(|v| v != 0),
                )?;
                if exists {
                    conn.execute(
                        &format!("DELETE FROM {table} WHERE workflow_execution_id=?1"),
                        params![&member.session_id],
                    )?;
                }
            }
        }
        Ok(())
    }
    fn delete_family_preserving_messages_tx(
        &self,
        conn: &Connection,
        family: &Family,
    ) -> Result<(), FamilyExecutionError> {
        let tx = noko_store_sqlite::Tx::from_connection(conn)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        let ids = family
            .members
            .iter()
            .map(|m| SessionId::new(m.session_id.clone()))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        noko_store_sqlite::payload::delete_family(&tx, &ids)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        Ok(())
    }
}
impl RetentionFaultHook for Adapter {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SecondaryCleanup for Adapter {
    fn cleanup(&self, session_id: &str) -> Result<bool, RecoveryError> {
        // Artifacts may have a session-named directory. Memory databases are
        // owner-scoped and named by memory ID, not by session; preserve them.
        Ok(self.artifacts.cleanup(session_id))
    }
    fn retained(&self, session_id: &str) -> bool {
        self.artifacts.retained(session_id)
    }
}
