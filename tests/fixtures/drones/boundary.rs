use noko_ai_agents::{
    core::{AgentError, SessionConfig, TurnResult},
    executor::{BoxFuture, ClientHandle, Executor, ScriptedExecutor, ScriptedSession, Session},
};
use noko_runner::dispatch::{AttemptEventSink, AttemptExecutionContext, ObservedBackendEvent};
use noko_session::AdapterFuture;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Capture {
    inner: ScriptedExecutor,
    configs: Mutex<Vec<SessionConfig>>,
}
impl Executor for Capture {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        self.configs.lock().unwrap().push(config.clone());
        self.inner.open_session(config, client)
    }
}
struct Sink;
impl AttemptEventSink for Sink {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}
pub async fn verify(mut payload: Value, patch: &Value, working_dir: std::path::PathBuf) {
    use noko_ai_agents::core::{ToolPolicyPreset, Vendor};
    use noko_runner::runner::dispatch::MonitoredKind;
    payload
        .as_object_mut()
        .unwrap()
        .extend(patch.as_object().unwrap().clone());
    // The launcher normally supplies this workflow variable at runtime.
    payload["variables"] = json!({"variables.prompt": "inspect workspace"});
    let executor = Arc::new(Capture {
        inner: ScriptedExecutor::new(vec![ScriptedSession::new(
            vec![],
            TurnResult {
                result_text: "done".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            },
        )]),
        configs: Mutex::new(Vec::new()),
    });
    let host = noko_adapter::agent_routes::AgentRouteHost {
        executor: executor.clone(),
        env: BTreeMap::new(),
        working_dir,
        clock: Arc::new(noko_clock::SystemClock),
        default_deadline: Duration::from_secs(5),
        cleanup_timeout: Duration::from_secs(1),
        teardown_timeout: Duration::from_secs(1),
        resume_vendor_session: None,
        tool_kind_grants: Default::default(),
        sessions: Default::default(),
    };
    let route =
        noko_adapter::agent_routes::agent_route(&host, payload.as_object().unwrap()).unwrap();
    let MonitoredKind::Agent { adapter, .. } = route.kind else {
        panic!("expected agent route")
    };
    let ctx = AttemptExecutionContext {
        session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
        step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"agent"}))
            .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: Duration::from_secs(1),
        events: Arc::new(Sink),
    };
    adapter
        .execute_monitored(&route.payload, &ctx)
        .await
        .unwrap();
    let configs = executor.configs.lock().unwrap();
    assert_eq!(configs.len(), 1);
    assert_eq!(configs[0].vendor, Vendor::Codex);
    assert_eq!(configs[0].model.as_deref(), Some("bound-model"));
    assert_eq!(
        configs[0].tool_policy_preset,
        Some(ToolPolicyPreset::ShellReadonly)
    );
}
