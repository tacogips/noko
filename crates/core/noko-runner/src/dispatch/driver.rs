//! Configured dispatch through the sequential runner's validation/publication seam.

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

fn route_matches(kind: &NodeKind, dispatch: &DispatchNode) -> bool {
    match dispatch {
        DispatchNode::Monitored => matches!(
            kind,
            NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
        ),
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
    })
}

impl StepExecutionDriver for DispatchDriver {
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        let node = self.nodes.get(&step.step.node_id)?;
        validate_route(&self.workflow, step, snapshot, node).ok()?;
        match node {
            DispatchNode::Projection => noko_session::resolve_inbox(snapshot, &step.step.id).ok(),
            _ => None,
        }
    }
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
            let kind = validate_route(&self.workflow, step, snapshot, node)?;
            let output = match node {
                DispatchNode::Monitored => {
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
                    let configuration = plugin_node(kind)
                        .and_then(|plugin| plugin.attributes.get("config"))
                        .map(|value| {
                            value.as_object().ok_or_else(|| StepFailure {
                                kind: FailureKind::PolicyBlocked,
                                message: "preflight plugin configuration is not an object".into(),
                                rerun_restart: None,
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
                            })
                        })
                        .transpose()?;
                    execute_plugin_for_workflow(
                        PluginDispatch {
                            step,
                            resolver: self.plugin_resolver.as_deref(),
                            executor: self.plugin_executor.as_deref(),
                            projector: self.projector.as_ref(),
                            attachments,
                            session_id: &snapshot.session_id.to_string(),
                            execution_id: &execution_id.to_string(),
                            input: input.clone(),
                            cancel,
                        },
                        PluginAuthoredContext {
                            version,
                            config: configuration,
                        },
                        &self.workflow.definition.authored().id,
                    )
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
            self.output.validate_in_session(step, snapshot, output)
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
mod tests {
    use super::*;
    use noko_clock::SystemClock;
    use noko_session::{
        AdapterFuture, NodeOutcome, PluginExecutionRequest, ProjectedAttachment, ProjectionError,
        SessionId, SessionStatus,
    };
    use noko_workflow::{
        model::{PluginId, WorkflowDefinition},
        placement::{Placement, PlacementTarget},
        plugin::AuthorizedPluginTarget,
        validate::{DefaultValidator, PluginCatalog, ValidationContext},
    };
    use serde_json::json;

    fn snapshot(workflow: &ValidatedWorkflow) -> SessionSnapshot {
        let now = Utc::now();
        let session_id = SessionId::new("session").unwrap();
        SessionSnapshot {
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
        }
    }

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
        let mut snapshot = snapshot(&workflow);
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

    struct PluginFixture;

    impl PluginExecutor for PluginFixture {
        fn execute_for_workflow<'a>(
            &'a self,
            target: &'a AuthorizedPluginTarget,
            request: &'a PluginExecutionRequest,
            authored: PluginAuthoredContext<'a>,
            workflow_id: &'a noko_workflow::model::WorkflowId,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async move {
                let mut outcome = self.execute_authored(target, request, authored).await?;
                outcome.output["workflow"] = json!(workflow_id.as_str());
                Ok(outcome)
            })
        }

        fn execute_authored<'a>(
            &'a self,
            target: &'a AuthorizedPluginTarget,
            request: &'a PluginExecutionRequest,
            authored: PluginAuthoredContext<'a>,
        ) -> AdapterFuture<'a, NodeOutcome> {
            assert!(
                matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "fixture")
            );
            Box::pin(async move {
                Ok(NodeOutcome {
                    output: json!({"authored": authored.config, "version": authored.version, "runtime": request.input}),
                })
            })
        }
        fn execute<'a>(
            &'a self,
            _: &'a AuthorizedPluginTarget,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            unreachable!("dispatch must use the configured hook")
        }

        fn execute_configured<'a>(
            &'a self,
            target: &'a AuthorizedPluginTarget,
            request: &'a PluginExecutionRequest,
            configuration: Option<&'a serde_json::Map<String, Value>>,
        ) -> AdapterFuture<'a, NodeOutcome> {
            assert!(
                matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "fixture")
            );
            Box::pin(async move {
                Ok(NodeOutcome {
                    output: json!({"authored": configuration, "runtime": request.input}),
                })
            })
        }
    }

    impl AttachmentProjector for PluginFixture {
        fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
            unreachable!("the fixture has no attachments")
        }
    }

    impl MonitoredOutput for PluginFixture {
        fn validate_and_stage(
            &self,
            _: &ValidatedStep,
            output: Value,
        ) -> Result<StagedStepOutput, String> {
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: Value::Null,
            })
        }

        fn publish(
            &self,
            _: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            unreachable!("the fixture only stages output")
        }
    }

    impl StepExecutionDriver for PluginFixture {
        fn execute_and_validate<'a>(
            &'a self,
            _: &'a ValidatedStep,
            _: &'a SessionSnapshot,
            _: &'a ExecutionId,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            unreachable!("the plugin route is not monitored")
        }

        fn publish(
            &self,
            _: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            unreachable!("the fixture only stages output")
        }
    }

    #[tokio::test]
    async fn dispatch_forwards_only_the_preflight_plugin_configuration() {
        let authored = json!({"enabled": true, "nested": ["fixture", {"count": 4}]});
        let runtime = json!({"config": {"enabled": false}, "value": "input"});
        let catalog = PluginCatalog {
            allowed: [PluginId::new("fixture").unwrap()].into(),
        };
        for (node, expected, version) in [
            (
                json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "config":authored}]}),
                authored.clone(),
                None,
            ),
            (
                json!({"nodes":[{"id":"n", "kind":"addon", "addonId":"fixture", "config":authored}]}),
                authored.clone(),
                None,
            ),
            (
                json!({"nodeRegistry":[{"id":"n", "kind":"task", "addon":{"name":"fixture", "config":authored}}]}),
                authored.clone(),
                None,
            ),
            (
                json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture"}]}),
                Value::Null,
                None,
            ),
            (
                json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "version":"2"}]}),
                Value::Null,
                Some("2"),
            ),
            (
                json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "version":"1", "config":authored}]}),
                authored.clone(),
                Some("1"),
            ),
        ] {
            let mut source = json!({"id":"demo", "steps":[{"id":"step", "nodeId":"n"}]});
            source
                .as_object_mut()
                .unwrap()
                .extend(node.as_object().unwrap().clone());
            let definition =
                WorkflowDefinition::materialize(serde_json::from_value(source).unwrap()).unwrap();
            let workflow = Arc::new(
                DefaultValidator
                    .validate(
                        definition,
                        &ValidationContext {
                            catalog: &catalog,
                            actions: &[],
                        },
                    )
                    .unwrap(),
            );
            let snapshot = snapshot(&workflow);
            let driver = DispatchDriver {
                workflow,
                nodes: BTreeMap::from([(
                    NodeId::new("n").unwrap(),
                    DispatchNode::Plugin {
                        input: runtime.clone(),
                        attachments: vec![],
                    },
                )]),
                monitored: Arc::new(PluginFixture),
                output: Arc::new(PluginFixture),
                clock: Arc::new(SystemClock),
                plugin_resolver: None,
                plugin_executor: Some(Arc::new(PluginFixture)),
                projector: Arc::new(PluginFixture),
                distributed: None,
            };
            let output = driver
                .execute_and_validate(
                    &driver.workflow.steps[0],
                    &snapshot,
                    &ExecutionId::new("attempt").unwrap(),
                    CancellationToken::new(),
                )
                .await
                .unwrap();
            assert_eq!(
                output.accepted_output,
                json!({"authored": expected, "version": version, "runtime": runtime, "workflow": "demo"})
            );
            let mut wrong_snapshot = snapshot.clone();
            wrong_snapshot.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
            assert!(
                driver
                    .execute_and_validate(
                        &driver.workflow.steps[0],
                        &wrong_snapshot,
                        &ExecutionId::new("attempt").unwrap(),
                        CancellationToken::new(),
                    )
                    .await
                    .is_err()
            );
        }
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
