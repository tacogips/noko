//! In-process ACP execution bound to a host-selected backend.
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Duration,
};

use noko_acp::{client::ClientHandler, wire::AcpError};
use noko_ai_agents::{
    agent::V1_META_KEY,
    executor::{Executor, LiveFollowUp, LiveTurnIdentity},
    inproc::{Host, HostOptions},
    routing::{AcpMcpMode, validate_mcp_servers},
};
use noko_redact::Redactor;
use noko_runner::dispatch::{
    AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent, VENDOR_SESSION_EVENT_KIND,
};
use noko_session::{
    AdapterError, AdapterFuture, BackendSessionId, FollowUpSender, NodeAdapter, NodeOutcome,
    NodePayload, ToolPolicyPreset,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    AgentBackend,
    observed::ObservedHandler,
    permission::{PermissionHandler, PermissionLifetime, PermissionTransportDecorator},
};

/// Trusted dependencies and execution limits for an agent adapter.
pub struct AgentHostConfig {
    pub backend: AgentBackend,
    pub executor: Arc<dyn Executor>,
    pub handler: Arc<dyn ClientHandler>,
    pub options: HostOptions,
    pub cancel: CancellationToken,
    pub deadline: Duration,
    pub cleanup_timeout: Duration,
    pub redactor: Redactor,
}

/// Adapter configured by the trusted host before node input is accepted.
pub struct AgentAdapter {
    live: Mutex<Option<LiveBinding>>,
    run_lock: tokio::sync::Mutex<()>,
    generation: AtomicU64,
    executor: Arc<dyn Executor>,
    handler: Arc<dyn ClientHandler>,
    options: HostOptions,
    cancel: CancellationToken,
    deadline: Duration,
    cleanup_timeout: Duration,
    redactor: Redactor,
    #[cfg(test)]
    pub(crate) trace: Arc<Mutex<Vec<Value>>>,
}

struct LiveBinding {
    id: BackendSessionId,
    identity: LiveTurnIdentity,
    capability: Arc<dyn LiveFollowUp>,
    cancel: CancellationToken,
}

impl AgentAdapter {
    /// Creates a backend-bound adapter, rejecting invalid MCP configuration.
    pub fn new(config: AgentHostConfig) -> Result<Self, AdapterError> {
        let AgentHostConfig {
            backend,
            executor,
            handler,
            mut options,
            cancel,
            deadline,
            cleanup_timeout,
            redactor,
        } = config;
        if options.decorator.is_some() {
            return Err(AdapterError(
                "transport decorator already configured".into(),
            ));
        }
        let vendor = backend.vendor();
        options.agent_config.default_vendor = vendor;
        options.agent_config.default_config.vendor = vendor;
        options.agent_config.default_config.mcp_servers = validate_mcp_servers(
            AcpMcpMode::V2,
            vendor,
            &options.agent_config.default_config.mcp_servers,
        )
        .map_err(|_| AdapterError("invalid MCP configuration".into()))?;
        Ok(Self {
            live: Mutex::new(None),
            run_lock: tokio::sync::Mutex::new(()),
            generation: AtomicU64::new(0),
            executor,
            handler,
            options,
            cancel,
            deadline,
            cleanup_timeout,
            redactor,
            #[cfg(test)]
            trace: Arc::new(Mutex::new(Vec::new())),
        })
    }

    /// Returns a live backend identity when the ACP host can provide one.
    pub fn observed_backend_session(&self) -> Option<BackendSessionId> {
        self.live
            .lock()
            .ok()?
            .as_ref()
            .filter(|binding| !binding.cancel.is_cancelled())
            .map(|binding| binding.id.clone())
    }

    async fn run(
        &self,
        prompt: &str,
        cancel: CancellationToken,
        ctx: Option<&AttemptExecutionContext>,
    ) -> Result<NodeOutcome, AdapterError> {
        let _run_guard = self
            .run_lock
            .try_lock()
            .map_err(|_| AdapterError("agent adapter already running".into()))?;
        let generation = self
            .generation
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |value| {
                value.checked_add(1)
            })
            .map_err(|_| AdapterError("agent attempt generation exhausted".into()))?;
        let observation_failed = CancellationToken::new();
        let permission_denied = Arc::new(AtomicBool::new(false));
        let lt = PermissionLifetime::new();
        #[cfg(test)]
        {
            *lt.trace.lock().unwrap() = Some(self.trace.clone());
        }
        let options = HostOptions {
            env: self.options.env.clone(),
            agent_config: self.options.agent_config.clone(),
            pipe_capacity: self.options.pipe_capacity,
            clock: self.options.clock.clone(),
            decorator: Some(Arc::new(PermissionTransportDecorator(lt.clone()))),
        };
        let inner: Arc<dyn ClientHandler> = if let Some(ctx) = ctx {
            let clock = self.options.clock.clone();
            Arc::new(ObservedHandler {
                inner: self.handler.clone(),
                events: ctx.events.clone(),
                failed: observation_failed.clone(),
                permission_denied: permission_denied.clone(),
                event: Arc::new(move |payload| {
                    let body = payload.get("update").unwrap_or(&payload);
                    let kind = body.get("sessionUpdate").and_then(Value::as_str);
                    let streamed_text_delta = (kind == Some("agent_message_chunk"))
                        .then(|| {
                            body.pointer("/content/text")
                                .and_then(Value::as_str)
                                .map(str::to_owned)
                        })
                        .flatten();
                    ObservedBackendEvent {
                        kind: if kind == Some("permission_denied") {
                            "permission_denied"
                        } else {
                            "agent"
                        }
                        .into(),
                        is_heartbeat: kind == Some("heartbeat"),
                        backend_session_id: None,
                        streamed_text_delta,
                        payload,
                        observed_at: clock.now(),
                    }
                }),
            })
        } else {
            self.handler.clone()
        };
        let handler = Arc::new(PermissionHandler::new(
            inner,
            lt.clone(),
            self.redactor.clone(),
        ));
        let host = Host::new(self.executor.clone(), handler.clone(), options);
        let turn_cancel = cancel.child_token();
        let operation = async {
            host.client()
                .negotiate(&turn_cancel, json!({"protocolVersion":1}), None)
                .await
                .map_err(map_error)?;
            let config = &self.options.agent_config.default_config;
            let cwd = config
                .working_dir
                .as_ref()
                .and_then(|v| v.to_str())
                .filter(|v| std::path::Path::new(v).is_absolute())
                .ok_or_else(|| AdapterError("absolute working directory required".into()))?;
            let servers: Vec<Value> = config.mcp_servers.iter().map(|server| json!({"name":server.name,"type":server.server_type,"command":server.command,"args":server.args,"env":server.env.iter_exposed().map(|(name,value)| json!({"name":name,"value":value})).collect::<Vec<_>>()})).collect();
            let mut params = json!({"cwd":cwd,"mcpServers":servers});
            // The agent takes the vendor session to resume from the request,
            // not from its default configuration.
            if let Some(resume) = &config.vendor_session_id {
                params["_meta"] = json!({(V1_META_KEY):{"vendorSessionId":resume}});
            }
            let session = host
                .client()
                .connection()
                .call(&turn_cancel, "session/new", params)
                .await
                .map_err(map_error)?;
            let id = session
                .get("sessionId")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError("invalid ACP session response".into()))?;
            let capability = host.live_follow_up(id).await;
            let mut updates = capability.as_ref().map(|capability| capability.subscribe());
            let prompt_call = host.client().connection().call(
                &turn_cancel,
                "session/prompt",
                json!({"sessionId":id,"prompt":[{"type":"text","text":prompt}]}),
            );
            tokio::pin!(prompt_call);
            let response = loop {
                tokio::select! {
                    result = &mut prompt_call => break result.map_err(map_error)?,
                    changed = async { match &mut updates { Some(updates) => updates.changed().await.ok(), None => std::future::pending().await } } => {
                        if changed.is_none() { updates = None; continue; }
                        let identity = updates.as_ref().and_then(|receiver| receiver.borrow().clone());
                        if let (Some(identity), Some(capability), Some(ctx)) = (identity, capability.as_ref(), ctx) {
                            let id = BackendSessionId::new(format!("{generation}:{}:{}{}", identity.thread_id().len(), identity.thread_id(), identity.turn_id()))
                                .map_err(|_| AdapterError("invalid live backend identity".into()))?;
                            *self.live.lock().map_err(|_| AdapterError("live binding unavailable".into()))? = Some(LiveBinding {
                                id: id.clone(), identity, capability: capability.clone(), cancel: turn_cancel.clone(),
                            });
                            ctx.events.on_event(ObservedBackendEvent {
                                kind: "agent".into(), is_heartbeat: false, backend_session_id: Some(id),
                                streamed_text_delta: None, payload: json!({}), observed_at: self.options.clock.now(),
                            }).await?;
                        } else if let Ok(mut live) = self.live.lock() { *live = None; }
                    }
                }
            };
            if cancel.is_cancelled() {
                return Err(AdapterError("agent execution cancelled".into()));
            }
            let meta = &response["_meta"]["agentGateway"];
            // A turn that ends badly has still consumed what it reports.
            if let (Some(ctx), Some(usage)) = (ctx, usage_payload(&meta["usage"])) {
                ctx.events
                    .on_event(ObservedBackendEvent {
                        kind: noko_runner::usage::USAGE_EVENT_KIND.into(),
                        is_heartbeat: false,
                        backend_session_id: None,
                        streamed_text_delta: None,
                        payload: usage,
                        observed_at: self.options.clock.now(),
                    })
                    .await?;
            }
            validate_stop_reason(&response, permission_denied.load(Ordering::Acquire))?;
            // Only a successful turn binds the conversation to resume, and it
            // does so before any output contract is checked. An unusable id
            // leaves the turn without a binding.
            let resumable = meta
                .get("vendorSessionId")
                .and_then(Value::as_str)
                .and_then(|id| BackendSessionId::new(id).ok());
            if let (Some(ctx), Some(id)) = (ctx, resumable) {
                ctx.events
                    .on_event(ObservedBackendEvent {
                        kind: VENDOR_SESSION_EVENT_KIND.into(),
                        is_heartbeat: false,
                        backend_session_id: Some(id),
                        streamed_text_delta: None,
                        payload: json!({}),
                        observed_at: self.options.clock.now(),
                    })
                    .await?;
            }
            let text = meta
                .get("resultText")
                .and_then(Value::as_str)
                .unwrap_or_default();
            Ok(NodeOutcome {
                output: json!({"text":self.redactor.redact_str(text)}),
            })
        };
        tokio::pin!(operation);
        let result = tokio::select! {
            result = &mut operation => result,
            () = observation_failed.cancelled() => {
                turn_cancel.cancel();
                lt.cancel();
                let _ = tokio::time::timeout(self.cleanup_timeout, &mut operation).await;
                Err(AdapterError("agent event receipt failed".into()))
            },
            () = cancel.cancelled() => {
                turn_cancel.cancel();
                lt.cancel();
                let _ = tokio::time::timeout(self.cleanup_timeout, &mut operation).await;
                Err(AdapterError("agent execution cancelled".into()))
            },
            () = tokio::time::sleep(self.deadline) => {
                turn_cancel.cancel();
                lt.cancel();
                let _ = tokio::time::timeout(self.cleanup_timeout, &mut operation).await;
                Err(AdapterError("agent execution deadline exceeded".into()))
            },
        };
        turn_cancel.cancel();
        if let Ok(mut live) = self.live.lock() {
            *live = None;
        }
        lt.cancel();
        let settled = lt.wait_for_replies(self.cleanup_timeout).await;
        handler.finish(result.is_ok()).await;
        #[cfg(test)]
        self.trace
            .lock()
            .unwrap()
            .push(json!({"event":"host-close"}));
        let closed = host.close(self.cleanup_timeout).await;
        if !settled {
            return Err(AdapterError("permission cleanup timed out".into()));
        }
        if closed.is_err() {
            return Err(AdapterError("agent host close failed".into()));
        }
        if observation_failed.is_cancelled() {
            return Err(AdapterError("agent event receipt failed".into()));
        }
        result
    }
}

/// The gateway's reported token counts under Riela's usage keys. A reported
/// total wins; otherwise one is derived only when both directions were
/// reported. Nothing is reported as zero.
fn usage_payload(usage: &Value) -> Option<Value> {
    let count = |name: &str| usage.get(name).and_then(Value::as_u64);
    let input = count("inputTokens");
    let output = count("outputTokens");
    let total = count("totalTokens").or_else(|| {
        input
            .zip(output)
            .map(|(input, output)| input.saturating_add(output))
    });
    let payload: serde_json::Map<String, Value> = [
        ("input_tokens", input),
        ("output_tokens", output),
        ("cache_read_input_tokens", count("cachedInputTokens")),
        ("total_tokens", total),
    ]
    .into_iter()
    .filter_map(|(name, value)| value.map(|value| (name.to_owned(), json!(value))))
    .collect();
    (!payload.is_empty()).then_some(Value::Object(payload))
}

fn validate_stop_reason(response: &Value, permission_denied: bool) -> Result<(), AdapterError> {
    match response.get("stopReason").and_then(Value::as_str) {
        Some("end_turn") => Ok(()),
        Some("refusal") => Err(AdapterError("refusal".into())),
        Some("cancelled") if permission_denied => Err(AdapterError("permission-refused".into())),
        Some("cancelled") => Err(AdapterError("agent execution cancelled".into())),
        Some("max_tokens") => Err(AdapterError("agent execution exceeded token limit".into())),
        Some("max_turn_requests") => Err(AdapterError(
            "agent execution exceeded turn request limit".into(),
        )),
        _ => Err(AdapterError("agent returned an invalid stop reason".into())),
    }
}

fn map_error(error: AcpError) -> AdapterError {
    if error.code == -32602 {
        // Other invalid-parameter messages may echo vendor input and stay hidden.
        match noko_ai_agents::core::resume_refusal(&error.message) {
            Some(reason) => AdapterError(format!(
                "non-retryable ACP -32602 invalid parameters: {reason}"
            )),
            None => AdapterError("non-retryable ACP -32602 invalid parameters".into()),
        }
    } else {
        AdapterError("agent ACP request failed".into())
    }
}

impl NodeAdapter for AgentAdapter {
    fn execute<'a>(&'a self, payload: &'a NodePayload) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if payload.tool_policy.preset != ToolPolicyPreset::Default {
                return Err(AdapterError("unsupported tool policy".into()));
            }
            let prompt = payload
                .input
                .get("prompt")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError("prompt required".into()))?;
            self.run(prompt, self.cancel.clone(), None).await
        })
    }
}

impl MonitoredNodeAdapter for AgentAdapter {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if payload.tool_policy.preset != ToolPolicyPreset::Default {
                return Err(AdapterError("unsupported tool policy".into()));
            }
            let prompt = payload
                .input
                .get("prompt")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError("prompt required".into()))?;
            self.run(prompt, ctx.cancel.clone(), Some(ctx)).await
        })
    }
}

impl FollowUpSender for AgentAdapter {
    fn send_follow_up<'a>(
        &'a self,
        backend_session_id: &'a BackendSessionId,
        message: &'a str,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            let (capability, identity) = {
                let live = self
                    .live
                    .lock()
                    .map_err(|_| AdapterError("live binding unavailable".into()))?;
                let binding = live
                    .as_ref()
                    .filter(|binding| {
                        &binding.id == backend_session_id
                            && !binding.cancel.is_cancelled()
                            && !cancel.is_cancelled()
                    })
                    .ok_or_else(|| {
                        AdapterError("live backend session follow-up is unavailable".into())
                    })?;
                (binding.capability.clone(), binding.identity.clone())
            };
            capability
                .send(&identity, message, cancel)
                .await
                .map_err(|_| AdapterError("live backend follow-up failed".into()))
        })
    }
}

#[cfg(test)]
mod stop_reason_tests {
    use super::*;

    #[test]
    fn only_end_turn_succeeds() {
        assert!(validate_stop_reason(&json!({"stopReason":"end_turn"}), true).is_ok());
        assert_eq!(
            validate_stop_reason(&json!({"stopReason":"refusal"}), true)
                .unwrap_err()
                .0,
            "refusal"
        );
        assert_eq!(
            validate_stop_reason(&json!({"stopReason":"cancelled"}), true)
                .unwrap_err()
                .0,
            "permission-refused"
        );
        for (reason, expected) in [
            ("max_tokens", "agent execution exceeded token limit"),
            (
                "max_turn_requests",
                "agent execution exceeded turn request limit",
            ),
            ("cancelled", "agent execution cancelled"),
            ("unknown", "agent returned an invalid stop reason"),
        ] {
            assert_eq!(
                validate_stop_reason(&json!({"stopReason":reason}), false)
                    .unwrap_err()
                    .0,
                expected,
                "{reason}"
            );
        }
        assert_eq!(
            validate_stop_reason(&json!({}), false).unwrap_err().0,
            "agent returned an invalid stop reason"
        );
    }
}

#[cfg(test)]
mod usage_payload_tests {
    use super::*;

    #[test]
    fn reported_total_wins_over_the_derived_total() {
        let usage = json!({"inputTokens":7,"outputTokens":3,"totalTokens":42});
        assert_eq!(usage_payload(&usage).unwrap()["total_tokens"], 42);
        let usage = json!({"totalTokens":42});
        assert_eq!(usage_payload(&usage), Some(json!({"total_tokens":42})));
        let usage = json!({"inputTokens":7,"outputTokens":3});
        assert_eq!(usage_payload(&usage).unwrap()["total_tokens"], 10);
        assert_eq!(
            usage_payload(&json!({"inputTokens":7}))
                .unwrap()
                .get("total_tokens"),
            None
        );
    }
}
