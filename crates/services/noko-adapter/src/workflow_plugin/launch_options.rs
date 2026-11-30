//! Host-controlled grants for workflow plugin launches.

use std::time::Duration;

use noko_plugin::{
    invocation::ScopeSet,
    launcher::{AuthorizedAction, PluginLaunchHost, PluginWorkflowPaths},
};
use noko_sandbox::NetworkPolicy;
use noko_session::SessionId;
use noko_workflow::model::WorkflowId;

/// Trusted inputs used by a host to select a grant after action resolution.
pub struct WorkflowLaunchContext<'a> {
    pub workflow_id: &'a WorkflowId,
    pub action: &'a AuthorizedAction<'a>,
    pub host: &'a PluginLaunchHost,
    pub caller_ceiling: &'a ScopeSet,
    pub timeout: Duration,
}

/// Additional launch capabilities approved by the host for this invocation.
/// Scope and timeout remain bounded by the adapter's existing limits.
pub struct WorkflowLaunchGrant {
    pub workflow_paths: PluginWorkflowPaths,
    pub workflow_session_id: Option<SessionId>,
    pub network: NetworkPolicy,
}

/// Host policy selects grants from validated identity and the pinned action.
/// Returning `None` retains the isolated default.
pub trait WorkflowLaunchPolicy: Send + Sync {
    fn grant(&self, context: WorkflowLaunchContext<'_>) -> Option<WorkflowLaunchGrant>;
}
