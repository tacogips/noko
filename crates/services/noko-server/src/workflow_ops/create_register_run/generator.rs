//! Host-selected, proof-aware native workflow generation.
use super::Generator;
use noko_adapter::{NativeAdapter, NativeHostConfig, NativeLifecycle};
use noko_runner::dispatch::{
    AttemptEventSink, AttemptExecutionContext, LegacyTeardownPolicy, MonitoredNodeAdapter,
    ObservedBackendEvent,
};
use noko_session::{
    AdapterError, AdapterFuture, NodePayload, PluginExecutionIdentity, SessionEnvelope,
    StepEnvelope, ToolPolicy, ToolPolicyPreset,
};
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

const MAX_PROMPT: usize = 32 * 1024;
const MAX_RESULT: usize = 64 * 1024;
const MAX_TIMEOUT: Duration = Duration::from_secs(300);
const TEARDOWN_TIMEOUT: Duration = Duration::from_secs(2);

fn failure() -> AdapterError {
    AdapterError("workflow generation failed".into())
}

/// Configuration is supplied exclusively by the trusted host, never workflow input.
pub(super) struct NativeGenerator {
    pub backend: String,
    pub model: String,
    pub config: Arc<dyn Fn() -> NativeHostConfig + Send + Sync>,
}

struct Sink;
impl AttemptEventSink for Sink {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct CancelOnDrop(CancellationToken);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl Generator for NativeGenerator {
    fn generate<'a>(
        &'a self,
        id: &'a str,
        prompt: &'a str,
        backend: &'a str,
        model: &'a str,
        identity: &'a PluginExecutionIdentity,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, Vec<u8>> {
        Box::pin(async move {
            if backend != self.backend
                || model != self.model
                || prompt.is_empty()
                || prompt.len() > MAX_PROMPT
                || cancel.is_cancelled()
            {
                return Err(failure());
            }
            let mut config = (self.config)();
            if !super::production::confined(&config) || config.timeout > MAX_TIMEOUT {
                return Err(failure());
            }
            let timeout = config.timeout;
            config.lifecycle = Arc::new(NativeLifecycle::default());
            config
                .lifecycle
                .enable_execution_state(config.host.state_dir.clone());
            let adapter = NativeAdapter::new(config);
            let child_cancel = cancel.child_token();
            let _cancel_on_drop = CancelOnDrop(child_cancel.clone());
            let context = AttemptExecutionContext {
                session_envelope: SessionEnvelope {
                    session_id: identity.workflow_execution_id.clone(),
                },
                step_envelope: StepEnvelope {
                    execution_id: identity.step_execution_id.clone(),
                    step_id: noko_workflow::model::StepId::new("workflow-generator")
                        .map_err(|_| failure())?,
                },
                cancel: child_cancel.clone(),
                teardown_timeout: std::time::Duration::ZERO,
                events: Arc::new(Sink),
            };
            let mut input = serde_json::json!({"instruction":"Return only a JSON workflow definition with exactly the requested id, one agent node, and valid steps.", "id":id, "prompt":prompt});
            input.sort_all_objects();
            let stdin = serde_json::to_string(&input).map_err(|_| failure())?;
            if stdin.len() > MAX_RESULT {
                return Err(failure());
            }
            let payload = NodePayload {
                input: serde_json::json!({"stdin":stdin}),
                tool_policy: ToolPolicy {
                    preset: ToolPolicyPreset::ReadOnly,
                },
            };
            let mut execution = Box::pin(adapter.execute_monitored(&payload, &context));
            let outcome = tokio::select! {
                result = &mut execution => result?,
                () = cancel.cancelled() => {
                    child_cancel.cancel();
                    let _ = tokio::time::timeout(TEARDOWN_TIMEOUT, &mut execution).await;
                    return Err(failure());
                }
                () = tokio::time::sleep(timeout) => {
                    child_cancel.cancel();
                    let _ = tokio::time::timeout(TEARDOWN_TIMEOUT, &mut execution).await;
                    return Err(failure());
                }
            };
            drop(execution);
            match adapter.teardown_policy() {
                LegacyTeardownPolicy::MonitoredVerifiedBy(proof) => {
                    tokio::time::timeout(TEARDOWN_TIMEOUT, proof.stop_and_wait(&context))
                        .await
                        .map_err(|_| failure())??
                }
                _ => return Err(failure()),
            }
            if cancel.is_cancelled()
                || outcome
                    .output
                    .get("exitCode")
                    .and_then(serde_json::Value::as_i64)
                    != Some(0)
                || outcome
                    .output
                    .get("truncated")
                    .and_then(serde_json::Value::as_bool)
                    != Some(false)
            {
                return Err(failure());
            }
            let output = outcome
                .output
                .get("stdout")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(failure)?
                .as_bytes();
            if output.is_empty() || output.len() > MAX_RESULT {
                return Err(failure());
            }
            Ok(output.to_vec())
        })
    }
}

#[cfg(all(test, target_os = "macos"))]
#[path = "generator_tests.rs"]
mod tests;
