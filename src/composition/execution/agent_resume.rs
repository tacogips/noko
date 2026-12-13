//! Resolve an owned backend conversation receipt before launch.
use super::{host_overrides::AgentResume, owner::local_owner};
use crate::composition::session_store::LocalSessionStore;
use noko_runner::dispatch::VENDOR_SESSION_EVENT_KIND;
use noko_session::SessionId;
use noko_sqlitex::turso::params;
use noko_workflow::model::{NodeId, WorkflowDefinition};

pub(super) fn resolve(
    store: &LocalSessionStore,
    request: &AgentResume,
    definition: &WorkflowDefinition,
) -> Result<(NodeId, String), String> {
    let step = match &request.target_step {
        Some(id) => definition
            .steps()
            .iter()
            .find(|step| step.id.as_str() == id),
        None => super::entry::entry_step(definition),
    }
    .ok_or("target step not found")?;
    let session = match &request.session {
        Some(id) => id.clone(),
        None => {
            let execution = request
                .execution
                .as_ref()
                .ok_or("missing source execution")?;
            store.store.transaction(|tx| {
                let mut stmt = tx.connection().prepare("SELECT DISTINCT session_id FROM workflow_backend_event_receipts WHERE execution_id=?1 LIMIT 2").map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                let ids = stmt.query_map(params![execution], |row| row.get::<_, String>(0)).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                if ids.len() != 1 { return Err(noko_session::StoreError::NotFound); }
                Ok(ids[0].clone())
            }).map_err(|_| "source execution not found")?
        }
    };
    let session = SessionId::new(session).map_err(|_| "invalid source session")?;
    let snapshot = store
        .store
        .try_load_owned_snapshot(&session, local_owner().id())
        .map_err(|_| "source session unavailable")?
        .ok_or("source session not found")?
        .1;
    let execution = snapshot
        .executions
        .iter()
        .rev()
        .find(|execution| match &request.execution {
            Some(id) => execution.execution_id.as_str() == id,
            None => execution.node_id == step.node_id,
        })
        .ok_or("source execution not found")?;
    if execution.node_id != step.node_id {
        return Err("source execution node does not match".into());
    }
    let events = store
        .store
        .transaction(|tx| {
            noko_store_sqlite::backend_events::recent_backend_events_in(
                tx,
                &session,
                &execution.execution_id,
            )
        })
        .map_err(|_| "backend receipt unavailable")?;
    let id = events
        .iter()
        .rev()
        // Other receipts may carry live follow-up identities, which no vendor
        // accepts as a conversation id.
        .filter(|v| v.get("kind").and_then(|v| v.as_str()) == Some(VENDOR_SESSION_EVENT_KIND))
        .find_map(|v| {
            v.get("backendSessionId")
                .and_then(|v| v.as_str())
                .filter(|v| !v.is_empty())
        })
        .ok_or("backend session receipt not found")?;
    Ok((step.node_id.clone(), id.to_owned()))
}
