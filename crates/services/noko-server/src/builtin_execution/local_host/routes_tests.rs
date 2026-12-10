//! Step-specific agent route construction and dispatch.
use super::*;
use noko_ai_agents::executor::ScriptedExecutor;
use noko_clock::SystemClock;
use noko_runner::dispatch::{AttemptEventSink, ObservedBackendEvent};
use noko_session::{ExecutionId, NodeOutcome, SessionEnvelope, SessionId, StepEnvelope};
use noko_workflow::model::{NodeId, StepId};
use serde_json::json;
use std::sync::Mutex;
use tokio_util::sync::CancellationToken;

struct NoEvents;
impl AttemptEventSink for NoEvents {
    fn on_event<'a>(&'a self, _: ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

/// Records the composed prompts and tool policies that reach the backend.
#[derive(Default)]
struct Recorder(Mutex<Vec<(String, Value)>>, Mutex<Vec<ToolPolicyPreset>>);
impl MonitoredNodeAdapter for Recorder {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0
            .lock()
            .unwrap()
            .push((ctx.step_envelope.step_id.to_string(), payload.input.clone()));
        self.1.lock().unwrap().push(payload.tool_policy.preset);
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!({"text":"ok"}),
            })
        })
    }
}

fn host() -> AgentRouteHost {
    AgentRouteHost {
        executor: Arc::new(ScriptedExecutor::default()),
        env: BTreeMap::new(),
        working_dir: std::env::current_dir().unwrap(),
        clock: Arc::new(SystemClock),
        default_deadline: Duration::from_secs(1),
        cleanup_timeout: Duration::from_secs(1),
        teardown_timeout: Duration::from_secs(1),
        resume_vendor_session: None,
        tool_kind_grants: BTreeMap::new(),
        sessions: Default::default(),
    }
}

fn context(step: &str) -> AttemptExecutionContext {
    AttemptExecutionContext {
        session_envelope: SessionEnvelope {
            session_id: SessionId::new("session").unwrap(),
        },
        step_envelope: StepEnvelope {
            execution_id: ExecutionId::new("execution").unwrap(),
            step_id: StepId::new(step).unwrap(),
        },
        cancel: CancellationToken::new(),
        teardown_timeout: Duration::from_secs(1),
        events: Arc::new(NoEvents),
    }
}

fn shared_workflow() -> AuthoredWorkflow {
    serde_json::from_value(json!({
        "id":"flow", "description":"about",
        "prompts":{"workerSystemPromptTemplate":"workflow {{workflowId}}"},
        "nodes":[{"id":"agent", "kind":"agent"}],
        "steps":[{"id":"manage", "nodeId":"agent", "role":"manager"},
                 {"id":"work", "nodeId":"agent", "role":"worker"},
                 {"id":"plain", "nodeId":"agent"}]
    }))
    .unwrap()
}

#[tokio::test]
async fn shared_node_dispatches_the_route_of_each_step() {
    let node = NodeId::new("agent").unwrap();
    let payloads: NodePayloads = [(
        node.clone(),
        json!({"executionBackend":"codex-agent",
               "promptTemplate":"{{nodeKind}} {{nodeId}} {{topic}}",
               "systemPromptTemplate":"node"}),
    )]
    .into();
    // The authored node is inline, so give it the payload as its registry form.
    let mut workflow = shared_workflow();
    workflow.nodes = vec![serde_json::from_value(json!({"id":"agent"})).unwrap()];
    let recorder = Arc::new(Recorder::default());
    let source = AgentRouteSource::Replaced {
        host: Arc::new(host()),
        backend: recorder.clone(),
    };
    let driver = monitored_routes(
        &source,
        &workflow,
        &payloads,
        Arc::new(SystemClock),
        Arc::new(NoReceipt),
    )
    .unwrap();
    let config = &driver.nodes[&node];
    let MonitoredKind::Agent { adapter, .. } = &config.kind else {
        panic!("agent route expected");
    };
    for step in ["manage", "work", "plain"] {
        let mut payload = config.payload.clone();
        payload.input[STEP_INPUT_KEY] = json!({"requestVariables":{"topic":step}});
        adapter
            .execute_monitored(&payload, &context(step))
            .await
            .unwrap();
    }
    let seen = recorder.0.lock().unwrap();
    for ((step, input), (expected_step, role)) in
        seen.iter()
            .zip([("manage", "manager"), ("work", "worker"), ("plain", "task")])
    {
        assert_eq!(step, expected_step);
        assert_eq!(input["prompt"], format!("{role} {step} {step}"));
        let system = input["systemPrompt"].as_str().unwrap();
        assert!(
            system.starts_with("workflow flow\n\nnode\n\nRuntime variables are available"),
            "{system}"
        );
    }
    assert_eq!(seen.len(), 3);
}

struct NoReceipt;
impl BackendEventReceipt for NoReceipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

#[test]
fn description_is_the_prompt_without_a_template() {
    let mut workflow = shared_workflow();
    workflow.description = Some("workflow {{nodeKind}}".into());
    workflow.steps.as_mut().unwrap()[0]
        .attributes
        .insert("description".into(), json!("step {{nodeKind}}"));
    let bare = json!({"executionBackend":"codex-agent"});
    let payloads = NodePayloads::default();
    let routes = step_agent_routes(
        &host(),
        bare.as_object().unwrap(),
        &[(&workflow, &payloads)],
        &NodeId::new("agent").unwrap(),
        None,
    )
    .unwrap();
    for (step, prompt) in [("manage", "step manager"), ("work", "workflow worker")] {
        assert_eq!(
            routes[&StepId::new(step).unwrap()].1.input["prompt"],
            prompt
        );
    }
}

#[test]
fn missing_node_type_routes_only_with_a_resolvable_backend() {
    let node = NodeId::new("agent").unwrap();
    let workflow = |defaults: Value| -> AuthoredWorkflow {
        serde_json::from_value(json!({
            "id":"flow", "defaults":defaults,
            "nodes":[{"id":"agent"}],
            "steps":[{"id":"only", "nodeId":"agent"}]
        }))
        .unwrap()
    };
    let routed = |defaults: Value, payload: Value| {
        let payloads: NodePayloads = [(node.clone(), payload)].into();
        monitored_routes(
            &AgentRouteSource::Agents(Arc::new(host())),
            &workflow(defaults),
            &payloads,
            Arc::new(SystemClock),
            Arc::new(NoReceipt),
        )
        .unwrap()
        .nodes
        .contains_key(&node)
    };
    assert!(routed(
        json!({}),
        json!({"backendPolicy":{"allowed":["codex-agent"],"preferred":[],"modelByBackend":[]},"prompt":"p"})
    ));
    assert!(routed(
        json!({"backend":"codex-agent"}),
        json!({"prompt":"p"})
    ));
    assert!(!routed(json!({}), json!({"prompt":"p","model":"m"})));
}

#[tokio::test]
async fn step_route_keeps_the_dispatched_tool_policy() {
    let recorder = Arc::new(Recorder::default());
    let own = NodePayload {
        input: json!({"prompt":"p"}),
        tool_policy: ToolPolicy {
            preset: ToolPolicyPreset::Default,
        },
    };
    let agent = StepAgent {
        fallback: recorder.clone(),
        routes: [(
            StepId::new("work").unwrap(),
            (
                recorder.clone() as Arc<dyn MonitoredNodeAdapter>,
                own.clone(),
            ),
        )]
        .into(),
    };
    let presets = [ToolPolicyPreset::ReadOnly, ToolPolicyPreset::DenyAll];
    for preset in presets {
        let mut payload = own.clone();
        payload.tool_policy.preset = preset;
        agent
            .execute_monitored(&payload, &context("work"))
            .await
            .unwrap();
    }
    assert_eq!(*recorder.1.lock().unwrap(), presets);
}

#[test]
fn driver_end_session_run_clears_only_that_sessions_vendor_conversations() {
    use noko_runner::runner::execution::StepExecutionDriver;
    let node = NodeId::new("agent").unwrap();
    let payloads: NodePayloads = [(
        node.clone(),
        json!({"executionBackend":"codex-agent", "promptTemplate":"p"}),
    )]
    .into();
    let mut workflow = shared_workflow();
    workflow.nodes = vec![serde_json::from_value(json!({"id":"agent"})).unwrap()];
    let host = Arc::new(host());
    host.sessions.set("run-a", "work", "vendor-a".into());
    host.sessions.set("run-b", "work", "vendor-b".into());
    let source = AgentRouteSource::Agents(host.clone());
    let driver = monitored_routes(
        &source,
        &workflow,
        &payloads,
        Arc::new(SystemClock),
        Arc::new(NoReceipt),
    )
    .unwrap();
    driver.end_session_run(&SessionId::new("run-a").unwrap());
    assert_eq!(host.sessions.get("run-a", "work"), None);
    assert_eq!(
        host.sessions.get("run-b", "work").as_deref(),
        Some("vendor-b")
    );
}

#[test]
fn shared_step_with_only_a_session_policy_difference_conflicts() {
    let node = NodeId::new("agent").unwrap();
    let payloads: NodePayloads = [(
        node.clone(),
        json!({"executionBackend":"codex-agent", "promptTemplate":"p"}),
    )]
    .into();
    let build = |policy: serde_json::Value| -> AuthoredWorkflow {
        serde_json::from_value(json!({
            "id":"flow", "description":"about",
            "nodes":[{"id":"agent", "kind":"agent"}],
            "steps":[{"id":"work", "nodeId":"agent", "sessionPolicy": policy}]
        }))
        .unwrap()
    };
    let first = build(json!({"mode":"new"}));
    let second = build(json!({"mode":"reuse", "inheritFromStepId":"other"}));
    let payload = payloads[&node].as_object().unwrap().clone();
    let workflows = [(&first, &payloads), (&second, &payloads)];
    let error = match step_agent_routes(&host(), &payload, &workflows, &node, None) {
        Err(error) => error,
        Ok(_) => panic!("a sessionPolicy-only difference must conflict"),
    };
    assert!(error.message.contains("conflicting"), "{}", error.message);
}
