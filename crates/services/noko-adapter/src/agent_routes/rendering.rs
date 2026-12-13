//! Agent adapter that composes prompts when a step is dispatched.

use std::{sync::Arc, time::Duration};

use noko_ai_agents::{agent::AgentConfig, executor::Executor, inproc::HostOptions};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptExecutionContext, LegacyTeardownPolicy, MonitoredNodeAdapter, agent::STEP_INPUT_KEY,
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, NodePayload};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use super::{
    DenyPermissionClient,
    prompt::{Composed, StepPromptContext, compose},
    session_reuse::{RecordingSink, SessionPolicy, VendorSessions},
};
use crate::{AgentAdapter, AgentBackend, AgentHostConfig};

/// Everything needed to construct the backend adapter of one dispatch.
pub(super) struct BackendBinding {
    pub backend: AgentBackend,
    pub executor: Arc<dyn Executor>,
    pub env: std::collections::BTreeMap<String, String>,
    pub agent_config: AgentConfig,
    pub clock: Arc<dyn Clock>,
    pub deadline: Duration,
    pub cleanup_timeout: Duration,
}

impl BackendBinding {
    pub(super) fn adapter(
        &self,
        system_prompt: Option<String>,
        resume: Option<String>,
    ) -> Result<AgentAdapter, AdapterError> {
        let mut agent_config = self.agent_config.clone();
        agent_config.default_config.system_prompt = system_prompt;
        // A conversation of this run is newer than one bound from an earlier run.
        if resume.is_some() {
            agent_config.default_config.vendor_session_id = resume;
        }
        AgentAdapter::new(AgentHostConfig {
            backend: self.backend,
            executor: self.executor.clone(),
            handler: Arc::new(DenyPermissionClient),
            options: HostOptions {
                env: self.env.clone(),
                agent_config,
                pipe_capacity: 65536,
                clock: self.clock.clone(),
                decorator: None,
            },
            cancel: CancellationToken::new(),
            deadline: self.deadline,
            cleanup_timeout: self.cleanup_timeout,
            redactor: Redactor::new(),
        })
    }
}

/// Folds the system prompt into the prompt text for backends whose sessions
/// take no separate system prompt, as Riela combines them.
fn deliverable(backend: AgentBackend, mut composed: Composed) -> Composed {
    if matches!(
        backend,
        AgentBackend::CursorAcp
            | AgentBackend::KiroAcp
            | AgentBackend::MuseAcp
            | AgentBackend::OpenCodeAcp
            | AgentBackend::PiRpc
    ) && let Some(system) = composed.system_prompt.take()
        && !system.trim().is_empty()
    {
        composed.prompt = format!("{system}\n\n{}", composed.prompt);
    }
    composed
}

/// Template inputs retained for dispatch-time composition.
pub(super) struct PromptSource {
    pub payload: Map<String, Value>,
    pub context: StepPromptContext,
}

pub(super) fn node_payload_input(composed: &Composed) -> Value {
    let mut input = json!({"prompt": composed.prompt});
    if let Some(system) = &composed.system_prompt {
        input["systemPrompt"] = Value::String(system.clone());
    }
    input
}

pub(super) struct RenderingAgent {
    pub binding: BackendBinding,
    /// Absent for a route without workflow context.
    pub source: Option<PromptSource>,
    /// Host replacement for the vendor backend; it receives composed prompts.
    pub replacement: Option<Arc<dyn MonitoredNodeAdapter>>,
    pub session: SessionPolicy,
    pub sessions: Arc<VendorSessions>,
}

impl MonitoredNodeAdapter for RenderingAgent {
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.replacement
            .as_ref()
            .map_or(LegacyTeardownPolicy::Monitored, |backend| {
                backend.teardown_policy()
            })
    }

    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.sessions.end_run(session.as_str());
    }

    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let session = ctx.session_envelope.session_id.as_str();
            let step = ctx.step_envelope.step_id.as_str();
            let resumed = self
                .session
                .source(step)
                .and_then(|source| self.sessions.get(session, source));
            if resumed.is_some() && !self.binding.backend.resumes_vendor_session() {
                return Err(AdapterError(format!(
                    "{} session resume is unsupported",
                    self.binding.backend.label()
                )));
            }
            let recording = AttemptExecutionContext {
                events: Arc::new(RecordingSink {
                    inner: ctx.events.clone(),
                    sessions: self.sessions.clone(),
                    session: session.to_owned(),
                    step: step.to_owned(),
                }),
                ..ctx.clone()
            };
            let ctx = &recording;
            let composed = match (&self.source, payload.input.get(STEP_INPUT_KEY)) {
                (Some(source), Some(input)) => {
                    compose(&source.payload, &source.context, Some(input))?
                }
                _ => Composed {
                    prompt: payload
                        .input
                        .get("prompt")
                        .and_then(Value::as_str)
                        .ok_or_else(|| AdapterError("prompt required".into()))?
                        .to_owned(),
                    system_prompt: payload
                        .input
                        .get("systemPrompt")
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                },
            };
            let composed = deliverable(self.binding.backend, composed);
            let rendered = NodePayload {
                input: node_payload_input(&composed),
                tool_policy: payload.tool_policy.clone(),
            };
            match &self.replacement {
                Some(backend) => backend.execute_monitored(&rendered, ctx).await,
                None => {
                    if self.binding.backend == AgentBackend::Antigravity {
                        super::antigravity::ensure_ready(
                            &self.binding.agent_config.default_config,
                        )?;
                    }
                    self.binding
                        .adapter(composed.system_prompt, resumed)?
                        .execute_monitored(&rendered, ctx)
                        .await
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_prompt_is_combined_only_where_unsupported() {
        let composed = || Composed {
            prompt: "ask".into(),
            system_prompt: Some("rules".into()),
        };
        let combined = deliverable(AgentBackend::CursorAcp, composed());
        assert_eq!(combined.prompt, "rules\n\nask");
        assert_eq!(combined.system_prompt, None);
        let muse = deliverable(AgentBackend::MuseAcp, composed());
        assert_eq!(muse.prompt, "rules\n\nask");
        assert_eq!(muse.system_prompt, None);
        let separate = deliverable(AgentBackend::Codex, composed());
        assert_eq!(separate.prompt, "ask");
        assert_eq!(separate.system_prompt.as_deref(), Some("rules"));
    }
}
