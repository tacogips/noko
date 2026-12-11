//! Runner-facing, backend-independent interfaces.
use crate::model::{BackendSessionId, ExecutionId};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

/// Future returned by an object-safe adapter method.
pub type AdapterFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, AdapterError>> + Send + 'a>>;
/// Backend adapter error.
#[derive(Debug, thiserror::Error)]
#[error("adapter: {0}")]
pub struct AdapterError(pub String);
/// Result of executing a node.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeOutcome {
    pub output: Value,
}
/// Input passed to a node adapter.
#[derive(Debug, Clone, PartialEq)]
pub struct NodePayload {
    pub input: Value,
    pub tool_policy: ToolPolicy,
}
/// Tool access policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolPolicy {
    pub preset: ToolPolicyPreset,
}
/// Available tool-policy profiles.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolPolicyPreset {
    Default,
    ReadOnly,
    DenyAll,
}
/// Text template used for prompts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptTemplate {
    pub template: String,
}
/// Instructions carried across a handover.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HandoverContract {
    pub prompt: String,
}
/// Executes a node through a host adapter.
pub trait NodeAdapter: Send + Sync {
    fn execute<'a>(&'a self, payload: &'a NodePayload) -> AdapterFuture<'a, NodeOutcome>;
}
/// Executes a node over standard input and output.
pub trait StdioNodeExecutor: Send + Sync {
    fn execute_stdio<'a>(&'a self, payload: &'a NodePayload) -> AdapterFuture<'a, NodeOutcome>;
}
/// Sends a follow-up to an observed backend session.
pub trait FollowUpSender: Send + Sync {
    fn send_follow_up<'a>(
        &'a self,
        backend_session_id: &'a BackendSessionId,
        message: &'a str,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, ()>;
}
/// Host-provided authorized plugin action.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginAction {
    pub target: AuthorizedPluginTarget,
}
/// Plugin resolution failure.
#[derive(Debug, thiserror::Error)]
#[error("plugin resolution: {0}")]
pub struct PluginError(pub String);
/// Resolve only a target that was authorized at preflight.
pub trait PluginResolver: Send + Sync {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError>;
}
/// Request to execute a preflight-authorized plugin.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginExecutionRequest {
    pub operation_id: String,
    pub input: Value,
    pub attachments: Vec<ProjectedAttachment>,
    pub cancel: CancellationToken,
}
/// Authored plugin metadata, independent of caller input and manifest identity.
#[derive(Debug, Clone, Copy, Default)]
pub struct PluginAuthoredContext<'a> {
    pub version: Option<&'a str>,
    pub config: Option<&'a Map<String, Value>>,
}
/// Runner-owned identity for a Git finalization attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginExecutionIdentity {
    pub workflow_execution_id: crate::SessionId,
    pub step_execution_id: crate::ExecutionId,
    pub attempt: std::num::NonZeroU32,
    /// Immediate predecessor first, followed by older authenticated attempts.
    pub predecessors: Vec<crate::ExecutionId>,
}
/// Identity selected by the trusted workflow dispatcher for this invocation.
#[derive(Debug, Clone, Copy)]
pub struct PluginDispatchContext<'a> {
    pub workflow_id: &'a noko_workflow::model::WorkflowId,
    pub step_id: &'a noko_workflow::model::StepId,
    /// Trusted Git finalization identity, absent when provenance is unavailable.
    pub execution_identity: Option<&'a PluginExecutionIdentity>,
    /// Runner-selected provenance of the join delivered to this step, if unambiguous.
    pub fanout_join: Option<PluginFanoutJoinContext<'a>>,
}
/// Identity of a delivered local fanout join, selected by the runner.
#[derive(Debug, Clone, Copy)]
pub struct PluginFanoutJoinContext<'a> {
    pub parent_session_id: &'a crate::SessionId,
    pub source_execution_id: &'a crate::ExecutionId,
    pub group_id: &'a str,
}
/// An event emitted by an authorized plugin execution.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginExecutionEvent {
    pub kind: String,
    pub payload: Value,
}
/// Receives plugin events while execution is in progress.
pub trait PluginEventSink: Send + Sync {
    fn emit<'a>(&'a self, event: PluginExecutionEvent) -> AdapterFuture<'a, ()>;
}
/// Execute an authorized plugin asynchronously.
pub trait PluginExecutor: Send + Sync {
    /// Bind the authored route digest to authority held by a trusted host port.
    /// `None` preserves legacy reservation behavior; it does not grant effects.
    fn git_capability_digest(
        &self,
        _workflow_id: &noko_workflow::model::WorkflowId,
        _target: &AuthorizedPluginTarget,
        _base: &str,
    ) -> Result<Option<String>, AdapterError> {
        Ok(None)
    }
    /// Whether the trusted executor guarantees cancellation and teardown for this route.
    fn supports_step_timeout(
        &self,
        _workflow_id: &noko_workflow::model::WorkflowId,
        _target: &AuthorizedPluginTarget,
    ) -> bool {
        false
    }
    /// Whether the route's most recent invocation has no outstanding process ownership.
    fn step_teardown_verified(
        &self,
        _workflow_id: &noko_workflow::model::WorkflowId,
        _target: &AuthorizedPluginTarget,
    ) -> bool {
        false
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome>;
    /// Execute with configuration taken from the host-validated authored node.
    /// Configuration is separate from the caller's runtime input. Existing
    /// executors may continue to implement only `execute`.
    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        _configuration: Option<&'a Map<String, Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute(target, request)
    }
    /// Execute with validated authored metadata while preserving existing overrides.
    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_configured(target, request, authored.config)
    }
    /// Execute for the workflow validated by the dispatching host.
    /// Existing executors retain their authored execution behavior by default.
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        _workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(target, request, authored)
    }
    /// Execute with the current trusted workflow and resolved step identity.
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_for_workflow(target, request, authored, context.workflow_id)
    }
    /// Finalization is unavailable until a trusted host implements this side channel.
    fn execute_git_finalization<'a>(
        &'a self,
        _target: &'a AuthorizedPluginTarget,
        _request: &'a PluginExecutionRequest,
        _authored: PluginAuthoredContext<'a>,
        _context: PluginDispatchContext<'a>,
        _record: &'a crate::GitAttemptRecord,
    ) -> AdapterFuture<'a, crate::GitFinalizeOutcome> {
        Box::pin(async { Err(AdapterError("Git finalization unsupported".into())) })
    }
    /// Execute with an optional event sink; existing executors remain compatible.
    fn execute_with_events<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        _events: Option<Arc<dyn PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute(target, request)
    }
}
/// Receives the terminal event for a run.
pub trait RunEndObserver: Send + Sync {
    fn on_end(&self, event: &RunEvent);
}
/// A convergence violation, with Riela's `loop_stall` wire keys.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LoopStallEvent {
    pub workflow_id: String,
    pub session_id: String,
    pub status: crate::SessionStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_step_id: Option<String>,
    pub step_id: String,
    pub node_id: String,
    pub execution_id: String,
    pub loop_stall_gate_id: String,
    pub loop_stall_violation_kind: String,
    pub loop_stall_action: String,
    pub loop_stall_gate_visits: u64,
    pub loop_stall_repeated_rounds: u64,
    pub loop_stall_fingerprints: Vec<String>,
    pub loop_stall_policy_source: String,
    pub node_executions: u64,
}

/// The first loop budget violation, with Riela's `budget_exceeded` wire keys.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BudgetExceededEvent {
    pub workflow_id: String,
    pub session_id: String,
    pub status: crate::SessionStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_step_id: Option<String>,
    pub loop_budget_diagnostic: String,
    pub loop_budget_action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_budget_consumed_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_budget_max_total_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_budget_elapsed_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_budget_max_wall_clock_ms: Option<u64>,
    pub node_executions: u64,
}

/// Run events and their stable wire format.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub enum RunEvent {
    SessionStarted,
    StepStarted,
    BackendEvent,
    SilenceWarning,
    Handover,
    LoopStall(LoopStallEvent),
    BudgetExceeded(BudgetExceededEvent),
    StepCompleted,
    /// The session completed successfully.
    SessionCompleted,
    /// The session reached a failed terminal state.
    SessionFailed,
    /// The session was cancelled.
    SessionCancelled,
    StallDetected {
        idle_seconds: u64,
        consecutive_nudges: u32,
        handover_restarts: u32,
    },
    StallNudgeSent {
        nudge_index: u32,
        nudge_prompt: String,
    },
    StallRerunTriggered {
        restart_index: u32,
    },
    StallHandoverRestart {
        handover_restart_index: u32,
        previous_execution_id: ExecutionId,
    },
    StallExhausted {
        consecutive_nudges: u32,
        handover_restarts: u32,
    },
}

/// Limits for a follow-up delivery.
pub struct FollowUpBudget {
    pub check_interval: std::time::Duration,
    pub nudge_grace: std::time::Duration,
    pub supervisor_remaining: std::time::Duration,
}
/// Send only to an observed backend session, cancelling delivery at the earlier timeout or parent cancellation.
pub async fn send_observed_follow_up(
    sender: &dyn FollowUpSender,
    observed: Option<&BackendSessionId>,
    message: &str,
    parent: &CancellationToken,
    budget: &FollowUpBudget,
    clock: &dyn noko_clock::Clock,
) -> Result<(), AdapterError> {
    let id = observed.ok_or_else(|| AdapterError("backend session is not yet observed".into()))?;
    let child = parent.child_token();
    let mut send = sender.send_follow_up(id, message, child.clone());
    let mut deadline = clock.sleep(
        budget
            .check_interval
            .min(budget.nudge_grace)
            .min(budget.supervisor_remaining),
    );
    let mut cancelled = Box::pin(parent.cancelled());
    std::future::poll_fn(|context| {
        if cancelled.as_mut().poll(context).is_ready() {
            child.cancel();
            return std::task::Poll::Ready(Err(AdapterError("follow-up cancelled".into())));
        }
        if deadline.as_mut().poll(context).is_ready() {
            child.cancel();
            return std::task::Poll::Ready(Err(AdapterError(
                "follow-up delivery timed out".into(),
            )));
        }
        send.as_mut().poll(context)
    })
    .await
}

/// Session identity supplied to an adapter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionEnvelope {
    pub session_id: crate::SessionId,
}
/// Step identity supplied to an adapter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepEnvelope {
    pub execution_id: ExecutionId,
    pub step_id: noko_workflow::model::StepId,
}
/// Finalization evidence produced by a host.
#[derive(Debug, Clone, PartialEq)]
pub struct FinalizationEvidence {
    pub value: Value,
}
/// Receives proof that finalization has completed.
pub trait FinalizationAcknowledger {
    fn acknowledge(&self, evidence: &FinalizationEvidence) -> Result<(), crate::PublicationError>;
}
/// Persists terminal session state.
pub trait TerminalRecorder {
    fn record_terminal(&self, snapshot: &crate::SessionSnapshot) -> Result<(), crate::StoreError>;
}
/// Attachment supplied by a host.
#[derive(Debug, Clone, PartialEq)]
pub struct Attachment {
    pub value: Value,
}
/// Projected attachment contents.
#[derive(Debug, Clone, PartialEq)]
pub struct ProjectedAttachment {
    pub value: Value,
}
/// Projection boundary for attachments.
pub trait AttachmentProjector {
    fn project(
        &self,
        attachment: &Attachment,
    ) -> Result<ProjectedAttachment, crate::ProjectionError>;

    /// Project for a preflight-authorized target; ordinary projectors ignore the target.
    fn project_for_target(
        &self,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
        attachment: &Attachment,
    ) -> Result<ProjectedAttachment, crate::ProjectionError> {
        let _ = target;
        self.project(attachment)
    }
}
