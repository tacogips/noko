//! Host-bound deterministic scenario execution.

use std::sync::{Arc, Mutex};

use noko_runner::{
    dispatch::{
        AttemptExecutionContext, LegacyTeardownPolicy, MonitoredNodeAdapter, ObservedBackendEvent,
    },
    scenario::{ScenarioAdapter as Selector, ScenarioSelection},
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, NodePayload};
use serde_json::Value;

/// Trusted selection metadata and shared scenario state for an attempt.
pub struct ScenarioHostConfig {
    pub selector: Arc<Mutex<Selector>>,
    pub node_id: String,
    pub execution_index: usize,
    pub attempt: usize,
    pub fallback: Option<Arc<dyn MonitoredNodeAdapter>>,
    /// Constructs an event with host clock and identity metadata.
    pub usage_event: Arc<dyn Fn(Value) -> ObservedBackendEvent + Send + Sync>,
}

/// Executes a selected scenario response or delegates its fallback.
pub struct ScenarioAdapter {
    config: ScenarioHostConfig,
}

impl ScenarioAdapter {
    #[must_use]
    pub fn new(config: ScenarioHostConfig) -> Self {
        Self { config }
    }
}

impl MonitoredNodeAdapter for ScenarioAdapter {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if ctx.cancel.is_cancelled() {
                return Err(AdapterError("scenario execution cancelled".into()));
            }
            let selection = self
                .config
                .selector
                .lock()
                .map_err(|_| AdapterError("scenario selector unavailable".into()))?
                .select(
                    &self.config.node_id,
                    self.config.execution_index,
                    self.config.attempt,
                )
                .map_err(|_| AdapterError("scenario response unavailable".into()))?;
            match selection {
                ScenarioSelection::Fallback => match &self.config.fallback {
                    Some(fallback) => fallback.execute_monitored(payload, ctx).await,
                    None => Err(AdapterError("scenario fallback unavailable".into())),
                },
                ScenarioSelection::Response(response) => {
                    if let Some(usage) = response.usage {
                        ctx.events
                            .on_event((self.config.usage_event)(usage))
                            .await?;
                    }
                    response
                        .outcome
                        .map(|output| NodeOutcome { output })
                        .map_err(|_| AdapterError("scenario backend failed".into()))
                }
            }
        })
    }

    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.config
            .fallback
            .as_ref()
            .map_or(LegacyTeardownPolicy::Monitored, |adapter| {
                adapter.teardown_policy()
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::{Clock, FakeClock};
    use noko_runner::{
        dispatch::AttemptEventSink,
        scenario::{ScenarioMode, ScenarioResponse},
    };
    use noko_session::{SessionEnvelope, StepEnvelope, ToolPolicy, ToolPolicyPreset};
    use serde_json::json;
    use std::collections::BTreeMap;
    use tokio_util::sync::CancellationToken;

    struct Sink(Mutex<Vec<ObservedBackendEvent>>);
    impl AttemptEventSink for Sink {
        fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            self.0.lock().unwrap().push(event);
            Box::pin(async { Ok(()) })
        }
    }
    struct Fallback;
    impl MonitoredNodeAdapter for Fallback {
        fn execute_monitored<'a>(
            &'a self,
            _: &'a NodePayload,
            _: &'a AttemptExecutionContext,
        ) -> AdapterFuture<'a, NodeOutcome> {
            Box::pin(async {
                Ok(NodeOutcome {
                    output: json!("fallback"),
                })
            })
        }
        fn teardown_policy(&self) -> LegacyTeardownPolicy {
            LegacyTeardownPolicy::Unverified
        }
    }
    fn context(sink: Arc<Sink>) -> AttemptExecutionContext {
        AttemptExecutionContext {
            session_envelope: serde_json::from_value::<SessionEnvelope>(json!({"sessionId":"s"}))
                .unwrap(),
            step_envelope: serde_json::from_value::<StepEnvelope>(
                json!({"executionId":"e","stepId":"step"}),
            )
            .unwrap(),
            cancel: CancellationToken::new(),
            teardown_timeout: std::time::Duration::from_secs(1),
            events: sink,
        }
    }
    fn adapter(
        mode: ScenarioMode,
        fallback: Option<Arc<dyn MonitoredNodeAdapter>>,
    ) -> ScenarioAdapter {
        let responses = BTreeMap::from([(
            "node".to_owned(),
            vec![ScenarioResponse {
                outcome: Ok(json!("scripted")),
                usage: Some(json!({"tokens": 2})),
                interaction: None,
            }],
        )]);
        let now = FakeClock::new(std::time::SystemTime::now().into()).now();
        ScenarioAdapter::new(ScenarioHostConfig {
            selector: Arc::new(Mutex::new(Selector::new(mode, responses))),
            node_id: "node".into(),
            execution_index: 1,
            attempt: 1,
            fallback,
            usage_event: Arc::new(move |usage| ObservedBackendEvent {
                kind: "usage".into(),
                is_heartbeat: false,
                backend_session_id: None,
                streamed_text_delta: None,
                payload: usage,
                observed_at: now,
            }),
        })
    }
    fn payload() -> NodePayload {
        NodePayload {
            input: json!(null),
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::Default,
            },
        }
    }
    #[tokio::test]
    async fn scripted_usage_and_strict_exhaustion() {
        let sink = Arc::new(Sink(Mutex::new(Vec::new())));
        let ctx = context(sink.clone());
        let adapter = adapter(ScenarioMode::Strict, None);
        assert_eq!(
            adapter
                .execute_monitored(&payload(), &ctx)
                .await
                .unwrap()
                .output,
            json!("scripted")
        );
        assert_eq!(sink.0.lock().unwrap()[0].payload, json!({"tokens": 2}));
        assert!(adapter.execute_monitored(&payload(), &ctx).await.is_err());
    }
    #[tokio::test]
    async fn exhausted_script_delegates_and_preserves_fallback_fence() {
        let ctx = context(Arc::new(Sink(Mutex::new(Vec::new()))));
        let adapter = adapter(ScenarioMode::Fallback, Some(Arc::new(Fallback)));
        assert!(matches!(
            adapter.teardown_policy(),
            LegacyTeardownPolicy::Unverified
        ));
        adapter.execute_monitored(&payload(), &ctx).await.unwrap();
        assert_eq!(
            adapter
                .execute_monitored(&payload(), &ctx)
                .await
                .unwrap()
                .output,
            json!("fallback")
        );
    }
}
