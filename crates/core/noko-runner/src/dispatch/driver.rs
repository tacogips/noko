//! Configured dispatch through the sequential runner's validation/publication seam.

use crate::{
    dispatch::{
        placed::DistributedNodeExecutor,
        plugin::{PluginDispatch, execute_plugin},
        projection::execute_projection,
        sleep::{SleepOutcome, execute_sleep},
    },
    runner::{
        dispatch::MonitoredOutput,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use chrono::{DateTime, Utc};
use noko_clock::Clock;
use noko_distributed::model::{JobOutcome, NodeRequest};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, FailureKind, PluginExecutor, PluginResolver,
    SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{NodeId, NodeKind, StepId},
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

fn route_matches(kind: &NodeKind, dispatch: &DispatchNode) -> bool {
    match dispatch {
        DispatchNode::Monitored => matches!(
            kind,
            NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
        ),
        DispatchNode::Plugin { .. } => {
            matches!(kind, NodeKind::Plugin(_))
                || matches!(kind, NodeKind::Registry(registry) if registry.plugin.is_some())
        }
        DispatchNode::Projection => matches!(kind, NodeKind::Projection(_)),
        DispatchNode::Sleep { .. } => matches!(kind, NodeKind::Sleep(_)),
        DispatchNode::Placed { request, .. } => {
            !matches!(kind, NodeKind::Registry(_)) && request.node_kind == *kind
        }
    }
}

fn validate_route(
    workflow: &ValidatedWorkflow,
    step: &ValidatedStep,
    snapshot: &SessionSnapshot,
    dispatch: &DispatchNode,
) -> Result<(), StepFailure> {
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
    if source.id != snapshot.workflow_id
        || !workflow.steps.contains(step)
        || !node.is_some_and(|node| route_matches(&node.kind, dispatch))
    {
        return Err(StepFailure {
            kind: FailureKind::PolicyBlocked,
            message: "node dispatch does not match preflight".into(),
            rerun_restart: None,
        });
    }
    Ok(())
}

impl StepExecutionDriver for DispatchDriver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let node = self
                .nodes
                .get(&step.step.node_id)
                .ok_or_else(|| StepFailure::from("node dispatch is not configured".to_owned()))?;
            validate_route(&self.workflow, step, snapshot, node)?;
            let output = match node {
                DispatchNode::Monitored => {
                    return self
                        .monitored
                        .execute_and_validate(step, snapshot, execution_id, cancel)
                        .await;
                }
                DispatchNode::Plugin { input, attachments } => {
                    execute_plugin(PluginDispatch {
                        step,
                        resolver: self.plugin_resolver.as_deref(),
                        executor: self.plugin_executor.as_deref(),
                        projector: self.projector.as_ref(),
                        attachments,
                        session_id: &snapshot.session_id.to_string(),
                        execution_id: &execution_id.to_string(),
                        input: input.clone(),
                        cancel,
                    })
                    .await
                    .map_err(|error| StepFailure::from(error.to_string()))?
                    .output
                }
                DispatchNode::Projection => {
                    execute_projection(snapshot, &step.step.id)
                        .map_err(|error| StepFailure::from(error.to_string()))?
                        .input
                }
                DispatchNode::Sleep { deadline } => {
                    match execute_sleep(self.clock.as_ref(), *deadline, &cancel).await {
                        SleepOutcome::Completed => Value::Null,
                        SleepOutcome::Cancelled => {
                            return Err(StepFailure {
                                kind: FailureKind::Cancelled,
                                message: "sleep cancelled".into(),
                                rerun_restart: None,
                            });
                        }
                    }
                }
                DispatchNode::Placed { request, deadline } => {
                    let executor = self.distributed.as_ref().ok_or_else(|| StepFailure {
                        kind: FailureKind::PolicyBlocked,
                        message: "placed execution is unavailable".into(),
                        rerun_restart: None,
                    })?;
                    let mut request = request.as_ref().clone();
                    request.execution_key = format!("{}/{}", snapshot.session_id, execution_id);
                    if matches!(request.node_kind, NodeKind::Plugin(_)) {
                        request.preflight_plugin_target =
                            Some(step.plugin_target.clone().ok_or_else(|| StepFailure {
                                kind: FailureKind::PolicyBlocked,
                                message: "plugin target is not authorized".into(),
                                rerun_restart: None,
                            })?);
                    } else if step.plugin_target.is_some()
                        || request.preflight_plugin_target.is_some()
                    {
                        return Err(StepFailure {
                            kind: FailureKind::PolicyBlocked,
                            message: "placed node target does not match preflight".into(),
                            rerun_restart: None,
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
                .validate_and_stage(step, output)
                .map_err(StepFailure::from)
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
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::{SessionId, SessionStatus};
    use noko_workflow::{
        model::WorkflowDefinition,
        placement::{Placement, PlacementTarget},
        validate::{DefaultValidator, PluginCatalog, ValidationContext},
    };
    use serde_json::json;

    #[test]
    fn route_requires_preflight_step_workflow_and_kind() {
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap();
        let catalog = PluginCatalog::default();
        let workflow = DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap();
        let now = Utc::now();
        let session_id = SessionId::new("session").unwrap();
        let mut snapshot = SessionSnapshot {
            session_id: session_id.clone(),
            root_session_id: session_id,
            parent_session_id: None,
            workflow_id: workflow.definition.authored().id.clone(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let step = &workflow.steps[0];
        assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Monitored).is_ok());
        assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Projection).is_err());
        let mut changed_step = step.clone();
        changed_step.step.id = StepId::new("other").unwrap();
        assert!(
            validate_route(
                &workflow,
                &changed_step,
                &snapshot,
                &DispatchNode::Monitored
            )
            .is_err()
        );
        snapshot.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
        assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Monitored).is_err());
    }

    #[test]
    fn placed_kind_must_exactly_match_preflight() {
        let agent = NodeKind::Agent(Default::default());
        let mut request = NodeRequest {
            execution_key: String::new(),
            placement: Placement {
                target: PlacementTarget::default(),
                workspace: "workspace".into(),
                exports: vec![],
            },
            node_kind: agent.clone(),
            plugin_id: None,
            preflight_plugin_target: None,
            version: None,
            integrity_digest: None,
            input: Value::Null,
            exports: vec![],
        };
        let placed = |request| DispatchNode::Placed {
            request: Box::new(request),
            deadline: None,
        };
        assert!(route_matches(&agent, &placed(request.clone())));
        request.node_kind = NodeKind::Sleep(Default::default());
        assert!(!route_matches(&agent, &placed(request)));
        let different_agent =
            serde_json::from_value(json!({"kind":"agent", "prompt":"changed"})).unwrap();
        let request = placed(NodeRequest {
            execution_key: String::new(),
            placement: Placement {
                target: PlacementTarget::default(),
                workspace: "workspace".into(),
                exports: vec![],
            },
            node_kind: different_agent,
            plugin_id: None,
            preflight_plugin_target: None,
            version: None,
            integrity_digest: None,
            input: Value::Null,
            exports: vec![],
        });
        assert!(!route_matches(&agent, &request));
    }
}
