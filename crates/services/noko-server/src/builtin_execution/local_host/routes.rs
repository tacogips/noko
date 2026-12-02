use super::UnroutedOutput;
use noko_adapter::agent_routes::{AgentRouteHost, agent_route};
use noko_clock::Clock;
use noko_graphql::execution::ExecutionRejection;
use noko_runner::{
    dispatch::{BackendEventReceipt, MonitoredNodeAdapter},
    runner::dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind},
};
use noko_session::{NodePayload, ToolPolicy, ToolPolicyPreset};
use noko_workflow::{
    model::{AuthoredWorkflow, NodeKind, policy::resolve_stall_recovery},
    validate::NodePayloads,
};
use serde_json::Value;
use std::{collections::BTreeMap, sync::Arc, time::Duration};

#[derive(Clone)]
pub enum AgentRouteSource {
    Agents(Arc<AgentRouteHost>),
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
                        && payloads
                            .get(&node.id)
                            .and_then(|p| p.get("nodeType"))
                            .and_then(Value::as_str)
                            == Some("agent") =>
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
            let config = match source {
                AgentRouteSource::Agents(host) => {
                    let mut route_payload = payload
                        .as_object()
                        .ok_or_else(|| invalid("agent payload must be an object"))?
                        .clone();
                    route_payload.insert("id".into(), Value::String(node.id.to_string()));
                    agent_route(host, &route_payload).map_err(|e| invalid(e.to_string()))?
                }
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
