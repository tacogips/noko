//! Host-owned private-workflow resources and admission-backed dispatch.
use super::{binding, host, launcher::ContainerLauncher};
use crate::workflow_ops::{PrivateBackend, WorkflowOpsExecutor, context_authority, unauthorized};
use noko_session::{
    AdapterError, NodeOutcome, PluginAuthoredContext, PluginDispatchContext, PluginExecutionRequest,
};
use noko_workflow::{
    instance::sandbox::Sandbox,
    model::{WorkflowId, WorkflowSourcePin},
};
use std::{
    collections::BTreeMap,
    sync::Arc,
    time::{Duration, Instant},
};

// An independent host ceiling bounds authored timeouts and covers admission work.
const HOST_DEADLINE: Duration = Duration::from_secs(600);

/// A launcher bound to host-selected authority. No production constructor is
/// available until the guest readiness boundary is implemented.
pub struct PrivateHostResources {
    owner: String,
    origin: String,
    workflow: WorkflowId,
    backend: Arc<dyn PrivateBackend>,
    sandbox: Sandbox,
    launcher: ContainerLauncher,
    runtime_environment: BTreeMap<String, String>,
}
pub(in crate::workflow_ops) async fn dispatch(
    host: &WorkflowOpsExecutor,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
    context: PluginDispatchContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    let deadline = Instant::now()
        .checked_add(HOST_DEADLINE)
        .ok_or_else(unauthorized)?;
    let snapshot = context_authority::authenticate(host, request, context)?;
    let grant = host.grant.as_ref().ok_or_else(unauthorized)?;
    let policy = grant.private.as_ref().ok_or_else(unauthorized)?;
    let resources = policy.host.as_ref().ok_or_else(unauthorized)?;
    let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
    let owner = host.owner.as_deref().ok_or_else(unauthorized)?;
    if owner != resources.owner
        || host.origin.as_deref() != Some(resources.origin.as_str())
        || pin.origin_id != resources.origin
        || context.workflow_id != &resources.workflow
        || !Arc::ptr_eq(&policy.backend, &resources.backend)
    {
        return Err(unauthorized());
    }
    let catalog = host.catalog.as_ref().ok_or_else(unauthorized)?;
    let source = WorkflowSourcePin {
        origin_id: pin.origin_id.clone(),
        mutable_registry_digest: pin.mutable_registry_digest.clone(),
        definition_revision: pin.definition_revision.clone(),
    };
    let document = catalog
        .open_pinned_definition(&source)
        .map_err(|_| unauthorized())?;
    let node = binding::select(
        &document,
        &snapshot.metadata,
        context.workflow_id,
        context.step_id,
        authored,
    )?;
    if node.sandbox != resources.sandbox {
        return Err(unauthorized());
    }
    let call = host::Invocation {
        grant: Some(grant),
        ceiling: &host.ceiling,
        owner,
        workflow: context.workflow_id,
        version: node.version.as_deref(),
        sandbox: &node.sandbox,
        has_outer_container: false,
        config: node.config,
        environment: node.environment,
        runtime_environment: &resources.runtime_environment,
        deadline: Some(deadline),
    };
    let result = tokio::select! {
        biased;
        () = request.cancel.cancelled() => return Err(unauthorized()),
        result = host::execute(&resources.launcher, call) => result.map_err(|error| AdapterError(error.message().into()))?,
    };
    Ok(NodeOutcome {
        output: serde_json::json!({"rootOutput":result.root_output,"provider":result.provider,"model":result.model}),
    })
}

#[cfg(all(test, unix))]
#[path = "provision_tests.rs"]
mod tests;
