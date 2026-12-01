//! Owned ports for constructing a borrowed workflow adapter per invocation.
use super::{BuiltinWorkflow, WorkflowBinding, WorkflowCommand, WorkflowPluginAdapter};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    registry::PluginStore,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAction, PluginAuthoredContext, PluginError,
    PluginExecutionRequest, PluginExecutor, PluginResolver,
};
use noko_workflow::{model::WorkflowId, plugin::AuthorizedPluginTarget};
use std::{sync::Arc, time::Duration};

/// Host-owned commit finalization boundary. No workflow input can install this port.
pub trait GitCommitPort: Send + Sync {
    /// Bind the authored digest to the exact host-provisioned capability.
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError>;
    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome>;
}

/// Host-owned transport authority, bound independently of a Commit receipt.
pub trait GitTransportPort: Send + Sync {
    /// Bind the authored digest to the admitted repository capability.
    fn capability_digest(&self, base: &str) -> Result<String, AdapterError>;
    /// Execute only after the exact Commit predecessor has been authenticated.
    fn finalize<'a>(
        &'a self,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome>;
}

/// Host-owned ports. No authored input supplies any of these capabilities.
pub struct OwnedWorkflowPluginAdapter {
    pub workflow_id: WorkflowId,
    pub stores: Vec<Arc<PluginStore>>,
    pub admission: PluginAdmission,
    pub registry: PluginInvocationRegistry,
    pub host: PluginLaunchHost,
    pub bindings: Vec<WorkflowBinding>,
    pub commands: Arc<dyn WorkflowCommand>,
    pub builtins: Arc<dyn BuiltinWorkflow>,
    /// Explicit host authority; absent by default at production construction.
    pub git_commit: Option<Arc<dyn GitCommitPort>>,
    /// Explicit transport authority, absent by default.
    pub git_transport: Option<Arc<dyn GitTransportPort>>,
    pub caller_ceiling: ScopeSet,
    pub timeout: Duration,
}
impl OwnedWorkflowPluginAdapter {
    fn adapter<'a>(&'a self, stores: &'a [&'a PluginStore]) -> WorkflowPluginAdapter<'a> {
        WorkflowPluginAdapter {
            stores,
            admission: &self.admission,
            registry: &self.registry,
            host: &self.host,
            bindings: &self.bindings,
            commands: self.commands.as_ref(),
            builtins: self.builtins.as_ref(),
            caller_ceiling: self.caller_ceiling.clone(),
            timeout: self.timeout,
        }
    }
}
impl PluginResolver for OwnedWorkflowPluginAdapter {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        let stores: Vec<_> = self.stores.iter().map(Arc::as_ref).collect();
        self.adapter(&stores).resolve(target)
    }
}
impl PluginExecutor for OwnedWorkflowPluginAdapter {
    fn git_capability_digest(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
        base: &str,
    ) -> Result<Option<String>, AdapterError> {
        let AuthorizedPluginTarget::BuiltIn { canonical_id } = target else {
            return Ok(None);
        };
        let id = canonical_id.as_str();
        if !matches!(
            id,
            "noko/git-commit" | "noko/git-push" | "noko/git-publish-branch"
        ) {
            return Ok(None);
        }
        if workflow_id != &self.workflow_id || !self.caller_ceiling.contains(id) {
            return Err(AdapterError("Git finalization unauthorized".into()));
        }
        match id {
            "noko/git-commit" => self
                .git_commit
                .as_ref()
                .map(|port| port.capability_digest(base))
                .transpose(),
            _ => self
                .git_transport
                .as_ref()
                .map(|port| port.capability_digest(base))
                .transpose(),
        }
    }
    fn execute_git_finalization<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        Box::pin(async move {
            let no_effect = || noko_session::GitFinalizeOutcome {
                output: serde_json::json!({}),
                disposition: noko_session::GitDisposition::NoEffect,
            };
            let Some(identity) = context.execution_identity else {
                return Ok(no_effect());
            };
            let binding = &record.binding;
            let AuthorizedPluginTarget::BuiltIn { canonical_id } = target else {
                return Ok(no_effect());
            };
            let id = canonical_id.as_str();
            let route = match id {
                "noko/git-commit" => noko_session::GitRoute::Commit,
                "noko/git-push" => noko_session::GitRoute::Push,
                "noko/git-publish-branch" => noko_session::GitRoute::Publish,
                _ => return Ok(no_effect()),
            };
            if binding.route != route
                || context.workflow_id != &self.workflow_id
                || binding.workflow_id != self.workflow_id.as_str()
                || binding.step_id != context.step_id.as_str()
                || binding.session_id != identity.workflow_execution_id
                || binding.execution_id != identity.step_execution_id
                || record.ordinal != identity.attempt.get()
                || record.predecessors != identity.predecessors
                || request.cancel.is_cancelled()
                || !self.caller_ceiling.contains(id)
                || self.resolve(target).is_err()
            {
                return Ok(no_effect());
            }
            match route {
                noko_session::GitRoute::Commit => match self.git_commit.as_ref() {
                    Some(port) => port.finalize(request, authored, context, record).await,
                    None => Ok(no_effect()),
                },
                noko_session::GitRoute::Push | noko_session::GitRoute::Publish => {
                    if record.commit_predecessor.is_none() {
                        return Ok(no_effect());
                    }
                    match self.git_transport.as_ref() {
                        Some(port) => port.finalize(request, authored, context, record).await,
                        None => Ok(no_effect()),
                    }
                }
            }
        })
    }
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if context.workflow_id != &self.workflow_id
                || matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/array-gather" && !self.caller_ceiling.contains(canonical_id.as_str()))
            {
                return Err(AdapterError("invalid or unauthorized workflow".into()));
            }
            let stores: Vec<_> = self.stores.iter().map(Arc::as_ref).collect();
            self.adapter(&stores)
                .execute_for_step(target, request, authored, context)
                .await
        })
    }
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
    ) -> bool {
        workflow_id == &self.workflow_id && self.builtins.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
    ) -> bool {
        workflow_id == &self.workflow_id
            && self.builtins.step_teardown_verified(workflow_id, target)
    }

    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if workflow_id != &self.workflow_id {
                return Err(AdapterError("invalid or unauthorized workflow".into()));
            }
            let stores: Vec<_> = self.stores.iter().map(Arc::as_ref).collect();
            self.adapter(&stores)
                .execute_for_workflow(target, request, authored, workflow_id)
                .await
        })
    }
}

#[cfg(test)]
#[path = "owned_git_tests.rs"]
mod git_tests;
