//! Configured dispatch through the sequential runner's validation/publication seam.
mod git;
mod worker_model;

use crate::{
    dispatch::{
        placed::DistributedNodeExecutor,
        plugin::{PluginDispatch, execute_plugin_for_workflow},
        projection::execute_projection,
        sleep::{SleepOutcome, execute_sleep},
    },
    runner::{
        dispatch::MonitoredOutput,
        execution::{
            PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use chrono::{DateTime, Utc};
use noko_clock::Clock;
use noko_distributed::model::{JobOutcome, NodeRequest};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, FailureKind, PluginAuthoredContext,
    PluginExecutor, PluginResolver, SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{NodeId, NodeKind, PluginNode, StepId},
    validate::{ValidatedStep, ValidatedWorkflow},
};
use serde_json::Value;
use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

/// Explicit, preflight-derived runtime routing for a node.
pub enum DispatchNode {
    /// Delegate agent or standard I/O to the monitored driver.
    Monitored,
    /// A locally executed authorized plugin.
    Plugin {
        input: Value,
        attachments: Vec<Attachment>,
    },
    /// Project the current step inbox in the controller.
    Projection,
    /// Wait until an injected-clock deadline.
    Sleep { deadline: DateTime<Utc> },
    /// Execute a placed node without local fallback.
    Placed {
        request: Box<NodeRequest>,
        deadline: Option<DateTime<Utc>>,
    },
}

/// Routes configured nodes, then validates and publishes through the runner seam.
pub struct DispatchDriver {
    /// The same preflight result used by the runner to prepare the session.
    pub workflow: Arc<ValidatedWorkflow>,
    pub nodes: BTreeMap<NodeId, DispatchNode>,
    pub monitored: Arc<dyn StepExecutionDriver>,
    pub output: Arc<dyn MonitoredOutput>,
    pub clock: Arc<dyn Clock>,
    pub plugin_resolver: Option<Arc<dyn PluginResolver>>,
    pub plugin_executor: Option<Arc<dyn PluginExecutor>>,
    pub projector: Arc<dyn AttachmentProjector + Send + Sync>,
    pub distributed: Option<Arc<dyn DistributedNodeExecutor>>,
}

fn plugin_node(kind: &NodeKind) -> Option<&PluginNode> {
    match kind {
        NodeKind::Plugin(plugin) => Some(plugin),
        NodeKind::Registry(registry) => registry.plugin.as_ref(),
        _ => None,
    }
}

fn fanout_join_context<'a>(
    snapshot: &'a SessionSnapshot,
    step_id: &StepId,
) -> Option<noko_session::PluginFanoutJoinContext<'a>> {
    let active = snapshot.executions.last()?;
    let source = snapshot
        .executions
        .get(snapshot.executions.len().checked_sub(2)?)?;
    if &active.step_id != step_id
        || active.status != noko_session::ExecutionStatus::Running
        || source.status != noko_session::ExecutionStatus::Completed
    {
        return None;
    }
    let mut candidates = snapshot.messages.iter().filter_map(|message| {
        if &message.to_step_id != step_id
            || message.source_step_execution_id != source.execution_id
            || message.delivery_kind != noko_session::MessageDeliveryKind::Direct
            || message.lifecycle_status != noko_session::MessageLifecycleStatus::Delivered
        {
            return None;
        }
        let group_id = message
            .payload
            .get("fanoutJoin")?
            .get("groupId")?
            .as_str()?;
        Some(noko_session::PluginFanoutJoinContext {
            parent_session_id: &snapshot.session_id,
            source_execution_id: &message.source_step_execution_id,
            group_id,
        })
    });
    let candidate = candidates.next()?;
    if candidates.next().is_some() {
        None
    } else {
        Some(candidate)
    }
}

fn route_matches(kind: &NodeKind, dispatch: &DispatchNode) -> bool {
    match dispatch {
        DispatchNode::Monitored => {
            matches!(
                kind,
                NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
            ) || matches!(kind, NodeKind::Registry(reference) if reference.plugin.is_none())
        }
        DispatchNode::Plugin { .. } => plugin_node(kind).is_some(),
        DispatchNode::Projection => matches!(kind, NodeKind::Projection(_)),
        DispatchNode::Sleep { .. } => matches!(kind, NodeKind::Sleep(_)),
        DispatchNode::Placed { request, .. } => {
            !matches!(kind, NodeKind::Registry(_)) && request.node_kind == *kind
        }
    }
}

fn validate_route<'a>(
    workflow: &'a ValidatedWorkflow,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    dispatch: &DispatchNode,
) -> Result<&'a NodeKind, StepFailure> {
    let source = workflow.definition.authored();
    let node = source
        .nodes
        .iter()
        .find(|node| node.id == step.step.node_id)
        .or_else(|| {
            source
                .node_registry
                .iter()
                .find(|node| node.id == step.step.node_id)
        });
    node.filter(|node| {
        source.id == snapshot.workflow_id
            && workflow.steps.contains(step)
            && route_matches(&node.kind, dispatch)
    })
    .map(|node| &node.kind)
    .ok_or_else(|| StepFailure {
        kind: FailureKind::PolicyBlocked,
        message: "node dispatch does not match preflight".into(),
        rerun_restart: None,
        teardown: None,
    })
}

impl DispatchDriver {
    fn timeout_plugin(&self, step: &ValidatedStep) -> bool {
        let Some(target @ noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id }) =
            step.plugin_target.as_ref()
        else {
            return false;
        };
        canonical_id.as_str() == "noko/command-result"
            && matches!(
                self.nodes.get(&step.step.node_id),
                Some(DispatchNode::Plugin { .. })
            )
            && self.plugin_executor.as_ref().is_some_and(|executor| {
                executor.supports_step_timeout(&self.workflow.definition.authored().id, target)
            })
    }

    /// Replace the monitored driver used for monitored node routes.
    #[must_use]
    pub fn with_monitored_driver(mut self, driver: Arc<dyn StepExecutionDriver>) -> Self {
        self.monitored = driver;
        self
    }

    /// Verify that this exact monitored route is selected for this execution.
    #[must_use]
    pub fn selects_monitored_driver(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        driver: &Arc<dyn StepExecutionDriver>,
    ) -> bool {
        self.nodes.get(&step.step.node_id).is_some_and(|route| {
            matches!(route, DispatchNode::Monitored)
                && Arc::ptr_eq(&self.monitored, driver)
                && validate_route(&self.workflow, step, snapshot, route).is_ok()
        })
    }
}

fn record_pinned_callee_route(
    claim: &dyn noko_session::ClaimedSessionStore,
    snapshot: &SessionSnapshot,
    execution: &ExecutionId,
) -> Result<(), StepFailure> {
    let unrecorded =
        || StepFailure::from("unable to record cross-workflow callee route".to_owned());
    let digest = snapshot.metadata["externalPinChain"]
        .as_array()
        .and_then(|pins| pins.last())
        .and_then(|pin| pin["definitionDigest"].as_str())
        .ok_or_else(unrecorded)?;
    claim
        .record_route(
            snapshot,
            execution,
            &noko_session::pinned_callee_route_identity(digest),
        )
        .map_err(|_| unrecorded())
}

impl StepExecutionDriver for DispatchDriver {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.monitored.end_session_run(session);
    }

    fn is_monitored_route(&self, step: &ValidatedStep) -> bool {
        matches!(
            self.nodes.get(&step.step.node_id),
            Some(DispatchNode::Monitored)
        )
    }

    fn is_native_route(&self, step: &ValidatedStep) -> bool {
        self.is_monitored_route(step) && self.monitored.is_native_route(step)
    }

    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.monitored.fanout_workspace_root()
    }

    fn external_callees(
        &self,
    ) -> Option<&dyn crate::runner::fanout::external::ExternalCalleeResolver> {
        self.monitored.external_callees()
    }

    fn max_fanout_concurrency(&self) -> usize {
        self.monitored.max_fanout_concurrency()
    }

    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.timeout_plugin(step)
            || matches!(
                self.nodes.get(&step.step.node_id),
                Some(DispatchNode::Monitored)
            ) && self.monitored.requires_step_teardown_proof(step)
    }

    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.timeout_plugin(step)
            || git::cancellable(self, step)
            || matches!(
                self.nodes.get(&step.step.node_id),
                Some(DispatchNode::Monitored)
            ) && self.monitored.supports_step_timeout(step)
            || matches!(
                self.nodes.get(&step.step.node_id),
                Some(DispatchNode::Sleep { .. } | DispatchNode::Projection)
            )
    }

    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        if self.workflow.definition != workflow.definition || !workflow.steps.contains(step) {
            return false;
        }
        let Some(dispatch) = self.nodes.get(&step.step.node_id) else {
            return false;
        };
        let authored = workflow.definition.authored();
        let node = authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .find(|node| node.id == step.step.node_id);
        node.is_some_and(|node| route_matches(&node.kind, dispatch))
            && self.supports_step_timeout(step)
    }

    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        let node = self.nodes.get(&step.step.node_id)?;
        validate_route(&self.workflow, step, snapshot, node).ok()?;
        match node {
            DispatchNode::Projection => noko_session::resolve_inbox(snapshot, &step.step.id).ok(),
            DispatchNode::Monitored => self.monitored.history_input(step, snapshot),
            _ => None,
        }
    }
    fn git_attempt_request(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, StepFailure> {
        git::request(self, step, snapshot, execution_id)
    }
    fn record_git_route(
        &self,
        _step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution_id: &ExecutionId,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<(), StepFailure> {
        if noko_session::records_callee_route(&snapshot.metadata) {
            record_pinned_callee_route(claim, snapshot, execution_id)?;
        }
        Ok(())
    }
    fn execute_git_attempt<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        record: &'a noko_session::GitAttemptRecord,
        cancel: CancellationToken,
    ) -> crate::runner::execution::GitAttemptFuture<'a> {
        Box::pin(git::execute(self, step, snapshot, record, cancel))
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_owned(step, snapshot, execution_id, cancel, None)
    }
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a crate::runner::execution::OwnedPluginExecution>,
        claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            if snapshot.metadata.get("externalPinChain").is_some()
                && let Some(DispatchNode::Projection) = self.nodes.get(&step.step.node_id)
            {
                let node = &self.nodes[&step.step.node_id];
                validate_route(&self.workflow, step, snapshot, node)?;
                if let Some(claim) = claim {
                    claim
                        .record_route(snapshot, execution_id, "noko:projection:v1")
                        .map_err(|_| {
                            StepFailure::from(
                                "unable to record external projection route".to_owned(),
                            )
                        })?;
                }
            } else if noko_session::records_callee_route(&snapshot.metadata)
                && !self.is_monitored_route(step)
                && let Some(claim) = claim
            {
                // Add-on and plugin steps of a callee are bound to its pin, as
                // monitored attempts are.
                record_pinned_callee_route(claim, snapshot, execution_id)?;
            }
            self.execute_owned(step, snapshot, execution_id, cancel, owned)
                .await
        })
    }
    fn execute_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a crate::runner::execution::OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            if git::route(step).is_some() {
                return Err(StepFailure::from(
                    "Git finalization requires a staged reservation".to_owned(),
                ));
            }
            let node = self
                .nodes
                .get(&step.step.node_id)
                .ok_or_else(|| StepFailure::from("node dispatch is not configured".to_owned()))?;
            let kind = validate_route(&self.workflow, step, snapshot, node)?;
            worker_model::check(&self.workflow, step).map_err(|denial| StepFailure {
                kind: FailureKind::PolicyBlocked,
                message: denial.to_string(),
                rerun_restart: None,
                teardown: None,
            })?;
            let output = match node {
                DispatchNode::Monitored => {
                    let source = self.workflow.definition.authored();
                    let node = source
                        .nodes
                        .iter()
                        .chain(&source.node_registry)
                        .find(|node| node.id == step.step.node_id);
                    let defaults = source.defaults.stall_recovery.as_ref();
                    let node_policy = node.and_then(|node| node.stall_recovery.as_ref());
                    let step_policy = step.step.stall_recovery.as_ref();
                    if defaults.is_some() || node_policy.is_some() || step_policy.is_some() {
                        let policy = noko_workflow::model::policy::resolve_stall_recovery(
                            defaults,
                            node_policy,
                            step_policy,
                            None,
                        );
                        let output = self
                            .output
                            .requires_shared_staging()
                            .then_some(self.output.as_ref());
                        return self
                            .monitored
                            .execute_with_stall_policy(
                                step,
                                snapshot,
                                execution_id,
                                cancel,
                                output,
                                &policy,
                            )
                            .await;
                    }
                    if self.output.requires_shared_staging() {
                        return self
                            .monitored
                            .execute_with_publication(
                                step,
                                snapshot,
                                execution_id,
                                cancel,
                                self.output.as_ref(),
                            )
                            .await;
                    }
                    return self
                        .monitored
                        .execute_and_validate(step, snapshot, execution_id, cancel)
                        .await;
                }
                DispatchNode::Plugin { input, attachments } => {
                    let verified_route = self.timeout_plugin(step);
                    let configuration = plugin_node(kind)
                        .and_then(|plugin| plugin.attributes.get("config"))
                        .map(|value| {
                            value.as_object().ok_or_else(|| StepFailure {
                                kind: FailureKind::PolicyBlocked,
                                message: "preflight plugin configuration is not an object".into(),
                                rerun_restart: None,
                                teardown: None,
                            })
                        })
                        .transpose()?;
                    let version = plugin_node(kind)
                        .and_then(|plugin| plugin.attributes.get("version"))
                        .map(|value| {
                            value.as_str().ok_or_else(|| StepFailure {
                                kind: FailureKind::PolicyBlocked,
                                message: "preflight plugin version is not a string".into(),
                                rerun_restart: None,
                                teardown: None,
                            })
                        })
                        .transpose()?;
                    let input = if input.is_null()
                        && plugin_node(kind)
                            .is_some_and(|plugin| plugin.plugin_id.as_str() == "noko/json-compose")
                    {
                        snapshot
                            .messages
                            .iter()
                            .filter(|message| {
                                message.to_step_id == step.step.id
                                    && message.lifecycle_status
                                        == noko_session::MessageLifecycleStatus::Delivered
                                    && message.delivery_kind
                                        == noko_session::MessageDeliveryKind::Direct
                            })
                            .max_by_key(|message| message.created_order)
                            .map_or_else(|| input.clone(), |message| message.payload.clone())
                    } else {
                        input.clone()
                    };
                    let result = execute_plugin_for_workflow(
                        PluginDispatch {
                            step,
                            resolver: self.plugin_resolver.as_deref(),
                            executor: self.plugin_executor.as_deref(),
                            projector: self.projector.as_ref(),
                            attachments,
                            session_id: &snapshot.session_id.to_string(),
                            execution_id: &execution_id.to_string(),
                            fanout_join: fanout_join_context(snapshot, &step.step.id),
                            input,
                            cancel: cancel.clone(),
                        },
                        PluginAuthoredContext {
                            version,
                            config: configuration,
                        },
                        &self.workflow.definition.authored().id,
                        owned
                            .map(crate::runner::execution::OwnedPluginExecution::identity)
                            .filter(|identity| {
                                identity.workflow_execution_id == snapshot.session_id
                                    && identity.step_execution_id == *execution_id
                                    && snapshot.executions.last().is_some_and(|execution| {
                                        execution.execution_id == *execution_id
                                            && execution.step_id == step.step.id
                                            && execution.status
                                                == noko_session::ExecutionStatus::Running
                                    })
                            }),
                    )
                    .await;
                    let teardown = if verified_route {
                        let verified = self
                            .plugin_executor
                            .as_ref()
                            .zip(step.plugin_target.as_ref())
                            .is_some_and(|(executor, target)| {
                                executor.step_teardown_verified(
                                    &self.workflow.definition.authored().id,
                                    target,
                                )
                            });
                        Some(if verified {
                            crate::attempt::TeardownResult::Verified
                        } else {
                            crate::attempt::TeardownResult::Unverified
                        })
                    } else {
                        None
                    };
                    if teardown == Some(crate::attempt::TeardownResult::Unverified) {
                        return Err(StepFailure {
                            kind: FailureKind::PolicyBlocked,
                            message: "plugin teardown unverified".into(),
                            rerun_restart: None,
                            teardown,
                        });
                    }
                    result
                        .map_err(|error| StepFailure {
                            kind: if verified_route && cancel.is_cancelled() {
                                FailureKind::Cancelled
                            } else {
                                FailureKind::AdapterFailure
                            },
                            message: error.to_string(),
                            rerun_restart: None,
                            teardown,
                        })?
                        .output
                }
                DispatchNode::Projection => {
                    execute_projection(snapshot, &step.step.id)
                        .map_err(|error| StepFailure::from(error.to_string()))?
                        .input
                }
                DispatchNode::Sleep { deadline } => {
                    match execute_sleep(self.clock.as_ref(), *deadline, &cancel).await {
                        // An object, not null: a null output does not survive a durable reload.
                        SleepOutcome::Completed => Value::Object(Default::default()),
                        SleepOutcome::Cancelled => {
                            return Err(StepFailure {
                                kind: FailureKind::Cancelled,
                                message: "sleep cancelled".into(),
                                rerun_restart: None,
                                teardown: None,
                            });
                        }
                    }
                }
                DispatchNode::Placed { request, deadline } => {
                    let executor = self.distributed.as_ref().ok_or_else(|| StepFailure {
                        kind: FailureKind::PolicyBlocked,
                        message: "placed execution is unavailable".into(),
                        rerun_restart: None,
                        teardown: None,
                    })?;
                    let mut request = request.as_ref().clone();
                    request.execution_key = format!("{}/{}", snapshot.session_id, execution_id);
                    if matches!(request.node_kind, NodeKind::Plugin(_)) {
                        request.preflight_plugin_target =
                            Some(step.plugin_target.clone().ok_or_else(|| StepFailure {
                                kind: FailureKind::PolicyBlocked,
                                message: "plugin target is not authorized".into(),
                                rerun_restart: None,
                                teardown: None,
                            })?);
                    } else if step.plugin_target.is_some()
                        || request.preflight_plugin_target.is_some()
                    {
                        return Err(StepFailure {
                            kind: FailureKind::PolicyBlocked,
                            message: "placed node target does not match preflight".into(),
                            rerun_restart: None,
                            teardown: None,
                        });
                    }
                    let result = executor
                        .execute(request, *deadline, cancel)
                        .await
                        .map_err(|error| StepFailure::from(error.to_string()))?;
                    if result.outcome != JobOutcome::Succeeded {
                        return Err(StepFailure::from(
                            result
                                .error
                                .unwrap_or_else(|| "placed execution failed".into()),
                        ));
                    }
                    result.output
                }
            };
            self.output
                .validate_in_session(step, snapshot, output)
                .map_err(|mut failure| {
                    if self.timeout_plugin(step) {
                        failure.teardown = Some(crate::attempt::TeardownResult::Verified);
                    }
                    failure
                })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.output.publish(step, snapshot, execution)
    }

    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.output.publish_route(step, snapshot, execution)
    }

    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.output.publish_step(step, snapshot, execution)
    }
}

#[cfg(test)]
mod tests;
