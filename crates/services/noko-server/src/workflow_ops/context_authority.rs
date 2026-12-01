//! Durable execution authority for the read-only context operation.
use super::{WorkflowOpsExecutor, improve_context, unauthorized};
use noko_session::{
    AdapterError, ExecutionStatus, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, SessionStatus,
};
use noko_workflow::model::WorkflowId;

#[cfg(all(test, unix))]
#[path = "context_authority_tests.rs"]
mod tests;

struct History<'a> {
    store: &'a noko_store_sqlite::SqliteStore,
    origin: &'a str,
    current: &'a noko_session::SessionId,
}
impl improve_context::HistoryReader for History<'_> {
    fn recent(
        &self,
        owner: &str,
        workflow: &WorkflowId,
        limit: usize,
    ) -> Result<Vec<improve_context::AdmittedSession>, AdapterError> {
        let snapshots = self
            .store
            .recent_workflow_context_history(owner, workflow, self.origin, self.current, limit)
            .map_err(|_| unauthorized())?;
        Ok(snapshots
            .into_iter()
            .map(|snapshot| improve_context::AdmittedSession {
                owner: owner.into(),
                origin: self.origin.into(),
                pinned: true,
                snapshot,
            })
            .collect())
    }
}

pub(super) fn execute(
    host: &WorkflowOpsExecutor,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
    context: PluginDispatchContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    authenticate(host, request, context)?;
    let grant = host.grant.as_ref().ok_or_else(unauthorized)?;
    let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
    let owner = host.owner.as_deref().ok_or_else(unauthorized)?;
    let identity = context.execution_identity.ok_or_else(unauthorized)?;
    let store = host.store.as_ref().ok_or_else(unauthorized)?;
    let catalog = host.catalog.as_ref().ok_or_else(unauthorized)?;
    let reader = improve_context::CatalogDefinitionReader(catalog);
    let history = History {
        store,
        origin: &pin.origin_id,
        current: &identity.workflow_execution_id,
    };
    let output = improve_context::execute(
        &reader,
        &history,
        improve_context::ContextInvocation {
            grant,
            ceiling: &host.ceiling,
            owner,
            workflow: context.workflow_id,
            origin: host.origin.as_deref(),
            identity,
            authored,
        },
    )?;
    Ok(NodeOutcome { output })
}

/// Verify the owned, pinned root admission and exact currently running step.
pub(super) fn authenticate(
    host: &WorkflowOpsExecutor,
    request: &PluginExecutionRequest,
    context: PluginDispatchContext<'_>,
) -> Result<noko_session::SessionSnapshot, AdapterError> {
    let grant = host.grant.as_ref().ok_or_else(unauthorized)?;
    let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
    let owner = host.owner.as_deref().ok_or_else(unauthorized)?;
    let identity = context.execution_identity.ok_or_else(unauthorized)?;
    let store = host.store.as_ref().ok_or_else(unauthorized)?;
    if request.operation_id
        != noko_runner::dispatch::plugin::operation_id(
            identity.workflow_execution_id.as_str(),
            identity.step_execution_id.as_str(),
        )
    {
        return Err(unauthorized());
    }
    let loaded = store
        .load_owned_snapshot_with_admission(&identity.workflow_execution_id, owner)
        .map_err(|_| unauthorized())?
        .ok_or_else(unauthorized)?;
    let snapshot = loaded.snapshot;
    let expected = serde_json::json!({"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision});
    let admission = loaded.admission.as_ref().ok_or_else(unauthorized)?;
    if admission.get("version").and_then(|v| v.as_u64()) != Some(3)
        || admission.get("workflowSource") != Some(&expected)
        || snapshot.workflow_id != *context.workflow_id
        || snapshot.status != SessionStatus::Running
        || snapshot.root_session_id != snapshot.session_id
        || snapshot.parent_session_id.is_some()
        || snapshot.recovery_lineage.is_some()
        || snapshot.current_step_id.as_ref() != Some(context.step_id)
        || identity.attempt.get() != 1
        || !identity.predecessors.is_empty()
        || !snapshot.executions.last().is_some_and(|step| {
            step.execution_id == identity.step_execution_id
                && step.step_id == *context.step_id
                && step.attempt == identity.attempt.get()
                && step.status == ExecutionStatus::Running
        })
    {
        return Err(unauthorized());
    }
    Ok(snapshot)
}
