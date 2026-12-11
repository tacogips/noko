//! Strict, synthetic node responses for local executions.
use noko_runner::{
    dispatch::{AttemptExecutionContext, MonitoredNodeAdapter},
    scenario::{ScenarioAdapter, ScenarioMode, ScenarioResponse, ScenarioSelection},
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, NodePayload};
use serde::Deserialize;
use serde_json::{Map, Value};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    path::Path,
    sync::Mutex,
    time::Duration,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Scenario {
    mode: Mode,
    nodes: BTreeMap<String, Vec<Response>>,
    #[serde(default, rename = "turns")]
    _turns: Option<BTreeMap<String, Value>>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RielaResponse {
    provider: String,
    model: String,
    when: Value,
    payload: Value,
    #[serde(default)]
    usage: Option<Value>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Mode {
    Strict,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum Response {
    Delayed(Delayed),
    Output(Output),
    Error(Error),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Delayed {
    delay_ms: u64,
    output: Map<String, Value>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
#[serde(rename_all = "camelCase")]
struct Output {
    output: Map<String, Value>,
    /// Riela token usage keys, reported as the backend would.
    #[serde(default)]
    usage: Option<Value>,
    #[cfg(test)]
    #[serde(default)]
    emit_event: bool,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Error {
    error: String,
}

pub(crate) fn load(path: &Path) -> Result<(Scenario, [u8; 32]), super::build::BuildError> {
    use std::io::Read;
    let file =
        std::fs::File::open(path).map_err(|e| super::build::BuildError::Usage(e.to_string()))?;
    let mut bytes = Vec::new();
    file.take(1_048_577)
        .read_to_end(&mut bytes)
        .map_err(|e| super::build::BuildError::Usage(e.to_string()))?;
    if bytes.len() > 1_048_576 {
        return Err(super::build::BuildError::Usage(
            "scenario exceeds 1 MiB".into(),
        ));
    }
    let value: Value = serde_json::from_slice(&bytes)
        .map_err(|e| super::build::BuildError::Usage(e.to_string()))?;
    let scenario = if value.get("mode").is_some() || value.get("nodes").is_some() {
        serde_json::from_value(value).map_err(|e| super::build::BuildError::Usage(e.to_string()))?
    } else {
        let nodes: BTreeMap<String, RielaResponse> = serde_json::from_value(value)
            .map_err(|e| super::build::BuildError::Usage(e.to_string()))?;
        let nodes = nodes
            .into_iter()
            .map(|(id, response)| {
                let _ = (response.provider, response.model);
                let output = Map::from_iter([
                    ("when".into(), response.when),
                    ("payload".into(), response.payload),
                ]);
                (
                    id,
                    vec![Response::Output(Output {
                        output,
                        usage: response.usage,
                        #[cfg(test)]
                        emit_event: false,
                    })],
                )
            })
            .collect();
        Scenario {
            mode: Mode::Strict,
            nodes,
            _turns: None,
        }
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut hash = [0; 32];
    hash.copy_from_slice(digest.as_ref());
    Ok((scenario, hash))
}
pub(crate) struct Driver {
    state: Mutex<State>,
    step_nodes: BTreeMap<String, String>,
}
struct State {
    selector: ScenarioAdapter,
    delays: BTreeMap<String, VecDeque<u64>>,
    #[cfg(test)]
    events: BTreeMap<String, VecDeque<bool>>,
}
impl Scenario {
    pub(crate) fn retain_nodes(&mut self, nodes: &BTreeSet<String>) {
        self.nodes.retain(|id, _| nodes.contains(id));
    }
    pub(crate) fn ensure_covers(
        &self,
        nodes: &BTreeSet<String>,
    ) -> Result<(), super::build::BuildError> {
        if self.nodes.keys().cloned().collect::<BTreeSet<_>>() != *nodes {
            return Err(super::build::BuildError::Usage(
                "scenario nodes do not match agent nodes".into(),
            ));
        }
        Ok(())
    }
    pub(crate) fn into_driver(
        self,
        step_nodes: BTreeMap<String, String>,
    ) -> Result<Driver, &'static str> {
        let Mode::Strict = self.mode;
        let mut responses = BTreeMap::new();
        let mut delays = BTreeMap::new();
        #[cfg(test)]
        let mut events = BTreeMap::new();
        for (node, values) in self.nodes {
            let mut items = Vec::new();
            let mut node_delays = VecDeque::new();
            #[cfg(test)]
            let mut node_events = VecDeque::new();
            for value in values {
                #[cfg(test)]
                node_events.push_back(matches!(&value, Response::Output(o) if o.emit_event));
                let mut usage = None;
                let (outcome, delay) = match value {
                    Response::Delayed(d) if d.delay_ms <= 600_000 => {
                        (Ok(Value::Object(d.output)), d.delay_ms)
                    }
                    Response::Delayed(_) => return Err("scenario delay exceeds 600000 ms"),
                    Response::Output(o) => {
                        usage = o.usage;
                        (Ok(Value::Object(o.output)), 0)
                    }
                    Response::Error(e) => (Err(e.error), 0),
                };
                node_delays.push_back(delay);
                items.push(ScenarioResponse {
                    outcome,
                    usage,
                    interaction: None,
                });
            }
            #[cfg(test)]
            events.insert(node.clone(), node_events);
            delays.insert(node.clone(), node_delays);
            responses.insert(node, items);
        }
        Ok(Driver {
            state: Mutex::new(State {
                selector: ScenarioAdapter::new(ScenarioMode::Strict, responses),
                delays,
                #[cfg(test)]
                events,
            }),
            step_nodes,
        })
    }
}
impl MonitoredNodeAdapter for Driver {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let node = self
                .step_nodes
                .get(ctx.step_envelope.step_id.as_str())
                .ok_or_else(|| AdapterError("scenario node unavailable".into()))?;
            let (response, delay, emit_event) = {
                let mut state = self
                    .state
                    .lock()
                    .map_err(|_| AdapterError("scenario selector unavailable".into()))?;
                let response = state
                    .selector
                    .select(node, 1, 1)
                    .map_err(|_| AdapterError("scenario response unavailable".into()))?;
                let ScenarioSelection::Response(response) = response else {
                    return Err(AdapterError("scenario fallback unavailable".into()));
                };
                let delay = state
                    .delays
                    .get_mut(node)
                    .and_then(VecDeque::pop_front)
                    .ok_or_else(|| AdapterError("scenario delay unavailable".into()))?;
                #[cfg(test)]
                let emit_event = state
                    .events
                    .get_mut(node)
                    .and_then(VecDeque::pop_front)
                    .unwrap_or(false);
                #[cfg(not(test))]
                let emit_event = false;
                (response, delay, emit_event)
            };
            if let Some(usage) = response.usage {
                ctx.events
                    .on_event(noko_runner::dispatch::ObservedBackendEvent {
                        kind: noko_runner::usage::USAGE_EVENT_KIND.into(),
                        is_heartbeat: false,
                        backend_session_id: None,
                        streamed_text_delta: None,
                        payload: usage,
                        observed_at: chrono::Utc::now(),
                    })
                    .await?;
            }
            if emit_event {
                ctx.events
                    .on_event(noko_runner::dispatch::ObservedBackendEvent {
                        kind: "scenario".into(),
                        is_heartbeat: false,
                        backend_session_id: None,
                        streamed_text_delta: None,
                        payload: Value::Null,
                        observed_at: chrono::Utc::now(),
                    })
                    .await?;
            }
            tokio::select! {
                _ = ctx.cancel.cancelled() => Err(AdapterError("scenario execution cancelled".into())),
                _ = tokio::time::sleep(Duration::from_millis(delay)) => response.outcome.map(|output| NodeOutcome { output }).map_err(AdapterError),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scenario_strict_never_falls_back() {
        let scenario: Scenario = serde_json::from_str(r#"{"mode":"strict","nodes":{}}"#).unwrap();
        let driver = scenario.into_driver(BTreeMap::new()).unwrap();
        assert!(
            driver
                .state
                .lock()
                .unwrap()
                .selector
                .select("missing", 1, 1)
                .is_err()
        );
        assert!(serde_json::from_str::<Scenario>(r#"{"mode":"fallback","nodes":{}}"#).is_err());
        assert!(
            serde_json::from_str::<Scenario>(
                r#"{"mode":"strict","nodes":{"n":[{"output":{},"other":1}]}}"#
            )
            .is_err()
        );
        let excessive: Scenario = serde_json::from_str(
            r#"{"mode":"strict","nodes":{"n":[{"delayMs":600001,"output":{}}]}}"#,
        )
        .unwrap();
        assert!(excessive.into_driver(BTreeMap::new()).is_err());
    }
    struct Sink;
    impl noko_runner::dispatch::AttemptEventSink for Sink {
        fn on_event(
            &self,
            _: noko_runner::dispatch::ObservedBackendEvent,
        ) -> AdapterFuture<'_, ()> {
            Box::pin(async { Ok(()) })
        }
    }

    fn context() -> AttemptExecutionContext {
        AttemptExecutionContext {
            session_envelope: serde_json::from_value(serde_json::json!({"sessionId":"s"})).unwrap(),
            step_envelope: serde_json::from_value(
                serde_json::json!({"executionId":"e","stepId":"step"}),
            )
            .unwrap(),
            cancel: tokio_util::sync::CancellationToken::new(),
            teardown_timeout: Duration::from_secs(1),
            events: std::sync::Arc::new(Sink),
        }
    }

    #[tokio::test]
    async fn scenario_maps_steps_errors_delays_and_cancellation() {
        let scenario: Scenario = serde_json::from_value(serde_json::json!({
            "mode": "strict", "nodes": {"node": [
                {"output": {"value": 1}}, {"error": "scripted error"},
                {"delayMs": 30, "output": {"value": 2}},
                {"delayMs": 60000, "output": {}}
            ]}
        }))
        .unwrap();
        let driver = scenario
            .into_driver(BTreeMap::from([("step".into(), "node".into())]))
            .unwrap();
        let ctx = context();
        let payload = NodePayload {
            input: Value::Null,
            tool_policy: noko_session::ToolPolicy {
                preset: noko_session::ToolPolicyPreset::Default,
            },
        };
        assert_eq!(
            driver
                .execute_monitored(&payload, &ctx)
                .await
                .unwrap()
                .output,
            serde_json::json!({"value": 1})
        );
        assert_eq!(
            driver
                .execute_monitored(&payload, &ctx)
                .await
                .unwrap_err()
                .0,
            "scripted error"
        );
        let started = std::time::Instant::now();
        assert_eq!(
            driver
                .execute_monitored(&payload, &ctx)
                .await
                .unwrap()
                .output,
            serde_json::json!({"value": 2})
        );
        assert!(started.elapsed() >= Duration::from_millis(30));
        ctx.cancel.cancel();
        assert_eq!(
            driver
                .execute_monitored(&payload, &ctx)
                .await
                .unwrap_err()
                .0,
            "scenario execution cancelled"
        );
    }
}
