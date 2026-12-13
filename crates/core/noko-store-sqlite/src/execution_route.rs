//! Host-recorded dispatch evidence, separate from mutable execution metadata.
use crate::SqliteStore;
use noko_session::{ExecutionId, SessionId, SessionSnapshot, StoreError};
use noko_sqlitex::turso::{OptionalExtension, params};

fn insert_route(
    connection: &noko_sqlitex::turso::Connection,
    session: &SessionId,
    execution: &ExecutionId,
    identity: Option<&str>,
) -> Result<(), StoreError> {
    let inserted = connection.execute(
        "INSERT INTO workflow_execution_routes(session_id,execution_id,identity) VALUES (?1,?2,?3) ON CONFLICT(session_id,execution_id) DO NOTHING",
        params![session.as_str(), execution.as_str(), identity],
    ).map_err(|error| StoreError::Backend(error.to_string()))?;
    if inserted == 1 {
        return Ok(());
    }
    let previous: Option<Option<String>> = connection.query_row(
        "SELECT identity FROM workflow_execution_routes WHERE session_id=?1 AND execution_id=?2",
        params![session.as_str(), execution.as_str()],
        |row| row.get(0),
    ).optional().map_err(|error| StoreError::Backend(error.to_string()))?;
    match previous {
        Some(previous) if previous.as_deref() == identity => Ok(()),
        _ => Err(StoreError::InvocationConflict),
    }
}

impl SqliteStore {
    /// Record direct-driver evidence only under the exact active attempt claim.
    ///
    /// The caller must authenticate the driver identity. This primitive does not
    /// establish authority for plugin routes or mixed-route recovery.
    pub fn record_claimed_direct_route(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        generation: &str,
        execution: &ExecutionId,
        identity: &str,
    ) -> Result<(), StoreError> {
        if identity.is_empty() || generation.is_empty() {
            return Err(StoreError::InvalidId);
        }
        self.immediate_transaction(|tx| {
            crate::attempt_proof::check_claim(tx, expected, owner, generation)?;
            let active: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4)",
                params![expected.session_id.as_str(), owner, generation, execution.as_str()],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(|e| StoreError::Backend(e.to_string()))?;
            if !active || !expected.executions.last().is_some_and(|entry| {
                &entry.execution_id == execution && entry.status == noko_session::ExecutionStatus::Running
            }) {
                return Err(StoreError::InvocationConflict);
            }
            insert_route(tx.connection(), &expected.session_id, execution, Some(identity))
        })
    }
    /// Record the route chosen for an existing running execution before dispatch.
    pub fn record_execution_route(
        &self,
        session: &SessionId,
        owner: &str,
        execution: &ExecutionId,
        identity: Option<&str>,
    ) -> Result<(), StoreError> {
        if identity == Some("") {
            return Err(StoreError::InvalidId);
        }
        self.immediate_transaction(|tx| {
            let (_, snapshot) = crate::session::load_owned(tx, session, owner)?
                .ok_or(StoreError::InvocationConflict)?;
            if !snapshot.executions.iter().any(|item| {
                &item.execution_id == execution
                    && item.status == noko_session::ExecutionStatus::Running
            }) {
                return Err(StoreError::InvocationConflict);
            }
            insert_route(tx.connection(), session, execution, identity)
        })
    }

    /// Require every persisted execution to have exactly the registered direct identity.
    pub fn direct_route_history_matches(
        &self,
        session: &SessionId,
        owner: &str,
        executions: &[ExecutionId],
        identity: &str,
    ) -> Result<bool, StoreError> {
        self.direct_route_history_matches_except(session, owner, executions, identity, None)
    }

    /// Verify all direct routes except the separately authenticated active Git execution.
    pub fn direct_route_history_matches_except(
        &self,
        session: &SessionId,
        owner: &str,
        executions: &[ExecutionId],
        identity: &str,
        excluded: Option<&ExecutionId>,
    ) -> Result<bool, StoreError> {
        if identity.is_empty() || executions.is_empty() {
            return Ok(false);
        }
        self.immediate_transaction(|tx| {
            let Some((_, snapshot)) = crate::session::load_owned(tx, session, owner)? else { return Ok(false); };
            if executions.len() != snapshot.executions.len() || !snapshot.executions.iter().zip(executions).all(|(a,b)| &a.execution_id == b) { return Ok(false); }
            for execution in executions {
                if excluded == Some(execution) { continue; }
                let route: Option<Option<String>> = tx.connection().query_row("SELECT identity FROM workflow_execution_routes WHERE session_id=?1 AND execution_id=?2", params![session.as_str(),execution.as_str()], |row| row.get(0)).optional().map_err(|e| StoreError::Backend(e.to_string()))?;
                if route.as_ref().and_then(|v| v.as_deref()) != Some(identity) { return Ok(false); }
            }
            Ok(true)
        })
    }
}
