use super::{UnroutedOutput, routes_session};
use noko_adapter::agent_routes::{AgentRouteHost, StepPromptContext, agent_route_for_step};
use noko_clock::Clock;
use noko_graphql::execution::ExecutionRejection;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, LegacyTeardownPolicy, MonitoredNodeAdapter,
        agent::STEP_INPUT_KEY,
    },
    runner::dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind},
};
use noko_session::{AdapterFuture, NodeOutcome, NodePayload, ToolPolicy, ToolPolicyPreset};
use noko_workflow::{
    agent_node::{default_backend, payload_node_type, pin_backend},
    model::{AuthoredWorkflow, NodeKind, StepRef, policy::resolve_stall_recovery},
    validate::NodePayloads,
};
use serde_json::Value;
use std::{collections::BTreeMap, sync::Arc, time::Duration};

#[derive(Clone)]
pub enum AgentRouteSource {
    Agents(Arc<AgentRouteHost>),
    /// Routes are built and prompts composed as for `Agents`, but `backend`
    /// receives the composed prompts instead of a vendor agent.
    Replaced {
        host: Arc<AgentRouteHost>,
        backend: Arc<dyn MonitoredNodeAdapter>,
    },
    Scenario(Arc<dyn MonitoredNodeAdapter>),
}
fn invalid(message: impl Into<String>) -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: message.into(),
    }
}
pub fn monitored_routes(
    source: &AgentRouteSource,
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    clock: Arc<dyn Clock>,
    receipt: Arc<dyn BackendEventReceipt>,
) -> Result<MonitoredDriver, ExecutionRejection> {
    monitored_routes_union(source, &[(workflow, payloads)], clock, receipt)
}
pub fn monitored_routes_union(
    source: &AgentRouteSource,
    workflows: &[(&AuthoredWorkflow, &NodePayloads)],
    clock: Arc<dyn Clock>,
    receipt: Arc<dyn BackendEventReceipt>,
) -> Result<MonitoredDriver, ExecutionRejection> {
    let mut nodes = BTreeMap::new();
    let mut identities = BTreeMap::new();
    for (workflow, payloads) in workflows {
        for node in workflow.nodes.iter().chain(&workflow.node_registry) {
            let payload = match &node.kind {
                NodeKind::Agent(agent) => payloads
                    .get(&node.id)
                    .cloned()
                    .unwrap_or_else(|| Value::Object(agent.attributes.clone())),
                NodeKind::Registry(registry)
                    if registry.plugin.is_none()
                        && payloads.get(&node.id).and_then(|payload| {
                            payload_node_type(payload, default_backend(&workflow.defaults))
                        }) == Some("agent") =>
                {
                    payloads[&node.id].clone()
                }
                _ => continue,
            };
            if let Some(existing) = identities.get(&node.id) {
                if existing != &payload {
                    return Err(invalid(format!(
                        "conflicting agent payload for {}",
                        node.id
                    )));
                }
                continue;
            }
            let agents =
                |host: &AgentRouteHost, replacement: Option<&Arc<dyn MonitoredNodeAdapter>>| {
                    let mut route_payload = payload
                        .as_object()
                        .ok_or_else(|| invalid("agent payload must be an object"))?
                        .clone();
                    route_payload.insert("id".into(), Value::String(node.id.to_string()));
                    pin_backend(&mut route_payload, default_backend(&workflow.defaults));
                    let first_step = workflow
                        .steps
                        .iter()
                        .flatten()
                        .find(|step| step.node_id == node.id);
                    let mut fallback_payload = route_payload.clone();
                    insert_fallback_prompt(&mut fallback_payload, workflow, first_step);
                    if let Some(step) = first_step {
                        routes_session::apply_step_policy(&mut fallback_payload, step);
                    }
                    let mut context = step_context(workflow, payloads, first_step);
                    if first_step.is_none() && workflow.steps.is_none() {
                        // Shorthand workflow: the implicit step is named by the node.
                        context.session_consumed =
                            routes_session::is_consumed(workflow, payloads, node.id.as_str());
                    }
                    context.node_kind = "task".into();
                    let mut config = agent_route_for_step(
                        host,
                        &fallback_payload,
                        context,
                        replacement.cloned(),
                    )
                    .map_err(|e| invalid(format!("agent node {}: {e}", node.id)))?;
                    let routes =
                        step_agent_routes(host, &route_payload, workflows, &node.id, replacement)?;
                    if let MonitoredKind::Agent { adapter, .. } = &mut config.kind {
                        *adapter = Arc::new(StepAgent {
                            fallback: adapter.clone(),
                            routes,
                        });
                    }
                    Ok::<_, ExecutionRejection>(config)
                };
            let config = match source {
                AgentRouteSource::Agents(host) => agents(host, None)?,
                AgentRouteSource::Replaced { host, backend } => agents(host, Some(backend))?,
                AgentRouteSource::Scenario(adapter) => MonitoredConfig {
                    kind: MonitoredKind::Agent {
                        adapter: adapter.clone(),
                        force_read_only: false,
                    },
                    payload: NodePayload {
                        input: Value::Null,
                        tool_policy: ToolPolicy {
                            preset: ToolPolicyPreset::Default,
                        },
                    },
                    stall: resolve_stall_recovery(None, None, None, None),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                },
            };
            identities.insert(node.id.clone(), payload);
            nodes.insert(node.id.clone(), config);
        }
    }
    Ok(MonitoredDriver {
        nodes,
        clock,
        receipt,
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(UnroutedOutput),
    })
}

/// Selects the prompt and agent configuration for the actual step, even when
/// multiple steps share the same workflow node.
struct StepAgent {
    fallback: Arc<dyn MonitoredNodeAdapter>,
    routes: BTreeMap<noko_workflow::model::StepId, (Arc<dyn MonitoredNodeAdapter>, NodePayload)>,
}

impl MonitoredNodeAdapter for StepAgent {
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.fallback.teardown_policy()
    }

    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.fallback.end_session_run(session);
        for (adapter, _) in self.routes.values() {
            adapter.end_session_run(session);
        }
    }

    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        let Some((adapter, own)) = self.routes.get(&ctx.step_envelope.step_id) else {
            return self.fallback.execute_monitored(payload, ctx);
        };
        let mut own = own.clone();
        // The caller's policy (read-only, deny-all) must reach the adapter so
        // that an unsupported policy still fails closed.
        own.tool_policy = payload.tool_policy.clone();
        if let Some(input) = payload.input.get(STEP_INPUT_KEY)
            && let Some(fields) = own.input.as_object_mut()
        {
            fields.insert(STEP_INPUT_KEY.into(), input.clone());
        }
        Box::pin(async move { adapter.execute_monitored(&own, ctx).await })
    }
}

type StepRoutes =
    BTreeMap<noko_workflow::model::StepId, (Arc<dyn MonitoredNodeAdapter>, NodePayload)>;

fn step_agent_routes(
    host: &AgentRouteHost,
    payload: &serde_json::Map<String, Value>,
    workflows: &[(&AuthoredWorkflow, &NodePayloads)],
    node_id: &noko_workflow::model::NodeId,
    replacement: Option<&Arc<dyn MonitoredNodeAdapter>>,
) -> Result<StepRoutes, ExecutionRejection> {
    let mut routes = BTreeMap::new();
    let mut roles = BTreeMap::new();
    for (workflow, payloads) in workflows {
        for step in workflow
            .steps
            .iter()
            .flatten()
            .filter(|step| &step.node_id == node_id)
        {
            let kind = step.role.map_or("task", |role| role.as_str());
            let mut step_payload = payload.clone();
            insert_fallback_prompt(&mut step_payload, workflow, Some(step));
            routes_session::apply_step_policy(&mut step_payload, step);
            let route = agent_route_for_step(
                host,
                &step_payload,
                step_context(workflow, payloads, Some(step)),
                replacement.cloned(),
            )
            .map_err(|e| invalid(format!("agent step {}: {e}", step.id)))?;
            // NodePayload excludes sessionPolicy, so compare it separately.
            let policy = step_payload.get("sessionPolicy").cloned();
            if let Some((previous_kind, previous_payload, previous_policy)) = roles.get(&step.id) {
                if *previous_kind != kind
                    || previous_payload != &route.payload
                    || previous_policy != &policy
                {
                    return Err(invalid("conflicting configuration for shared agent step"));
                }
                continue;
            }
            roles.insert(step.id.clone(), (kind, route.payload.clone(), policy));
            if let MonitoredKind::Agent { adapter, .. } = route.kind {
                routes.insert(step.id.clone(), (adapter, route.payload));
            }
        }
    }
    Ok(routes)
}

fn step_context(
    workflow: &AuthoredWorkflow,
    payloads: &NodePayloads,
    step: Option<&StepRef>,
) -> StepPromptContext {
    StepPromptContext {
        session_consumed: step
            .is_some_and(|step| routes_session::is_consumed(workflow, payloads, step.id.as_str())),
        workflow_id: workflow.id.to_string(),
        workflow_description: workflow.description.clone().unwrap_or_default(),
        step_id: step.map(|step| step.id.to_string()).unwrap_or_default(),
        node_kind: step
            .and_then(|step| step.role)
            .map(|role| role.as_str().to_owned())
            .unwrap_or_default(),
        worker_system_prompt_template: workflow
            .attributes
            .get("prompts")
            .and_then(|value| value.get("workerSystemPromptTemplate"))
            .and_then(Value::as_str)
            .map(str::to_owned),
    }
}

/// Without an authored template, the step or workflow description is the prompt.
fn insert_fallback_prompt(
    payload: &mut serde_json::Map<String, Value>,
    workflow: &AuthoredWorkflow,
    step: Option<&StepRef>,
) {
    let fallback = step
        .and_then(|step| step.attributes.get("description").and_then(Value::as_str))
        .or(workflow.description.as_deref());
    if !payload.contains_key("prompt")
        && !payload.contains_key("promptTemplate")
        && let Some(fallback) = fallback
    {
        payload.insert("prompt".into(), Value::String(fallback.to_owned()));
    }
}

#[cfg(test)]
#[path = "routes_tests.rs"]
mod step_route_tests;
