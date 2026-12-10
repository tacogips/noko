use super::{
    policy::{PiGrant, PiLaunchRequest, admit},
    wire::{self, AssistantEvent, Command, Event, Frame, Response, TEXT_LIMIT},
};
use crate::{
    core::{
        AGENT_PROTOCOL_VERSION, AgentError, AgentEvent, EnvMap, PermissionMode, SessionConfig,
        TurnInput, TurnResult, Usage, Vendor,
    },
    driver::proc::{DEFAULT_KILL_GRACE, spawn_piped_group, terminate_process_group},
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};
use std::{collections::BTreeSet, path::PathBuf, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, BufReader},
    process::{Child, ChildStdin, ChildStdout},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

const TIMEOUT: Duration = Duration::from_secs(120);

/// Host-confined pi launcher and its independent grants.
pub struct ConfinedPiExecutor {
    launcher: PathBuf,
    cwd: PathBuf,
    grant: PiGrant,
    clock: Arc<dyn noko_clock::Clock>,
}
impl ConfinedPiExecutor {
    /// Construct a pi launcher from trusted absolute paths.
    pub fn new(
        launcher: PathBuf,
        cwd: PathBuf,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Result<Self, AgentError> {
        if !launcher.is_absolute() || !cwd.is_absolute() {
            return Err(AgentError::InvalidParams(
                "pi launcher and working directory must be absolute".into(),
            ));
        }
        Ok(Self {
            launcher,
            cwd,
            grant: PiGrant::default(),
            clock,
        })
    }
    /// Allow a single catalog-selected OpenRouter model.
    pub fn with_allowed_model(mut self, model: String) -> Self {
        self.grant.allowed_models.insert(model);
        self
    }
    /// Allow the host-approved tool names at launch.
    pub fn with_allowed_tools(mut self, tools: BTreeSet<String>) -> Self {
        self.grant.allowed_tools = tools;
        self
    }
    /// Permit the host-provided live credential to reach pi.
    pub fn with_live_credential(mut self) -> Self {
        self.grant.live_credential = true;
        self
    }
}
struct PiSession {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    stderr: JoinHandle<()>,
    pgid: Option<u32>,
    clock: Arc<dyn noko_clock::Clock>,
    sequence: u64,
    prompted: bool,
    unknown_events: u64,
}
impl PiSession {
    fn id(&mut self) -> String {
        self.sequence += 1;
        format!("noko-{}", self.sequence)
    }
    async fn send(&mut self, command: &Command<'_>) -> Result<(), AgentError> {
        wire::write_command(
            self.stdin
                .as_mut()
                .ok_or_else(|| AgentError::Process("pi RPC stdin closed".into()))?,
            command,
        )
        .await
    }
    async fn response(&mut self, id: &str, command: &str) -> Result<Response, AgentError> {
        loop {
            match wire::read_frame(&mut self.stdout).await? {
                Frame::Response(response)
                    if response.id.as_deref() == Some(id) && response.command == command =>
                {
                    if !response.success {
                        return Err(AgentError::Process("pi RPC command rejected".into()));
                    }
                    return Ok(response);
                }
                Frame::Event(Event::Unknown) => self.unknown_events += 1,
                Frame::Event(Event::MessageEnd { message })
                    if message.get("stopReason").and_then(|v| v.as_str()) == Some("error") =>
                {
                    return Err(AgentError::Process("pi RPC provider error".into()));
                }
                Frame::Event(Event::AutoRetryEnd { success: false }) => {
                    return Err(AgentError::Process("pi RPC provider error".into()));
                }
                Frame::Event(
                    Event::Error
                    | Event::MessageUpdate {
                        assistant_message_event: AssistantEvent::Error,
                    },
                ) => return Err(AgentError::Process("pi RPC provider error".into())),
                Frame::Event(Event::ExtensionUiRequest { id, .. }) => {
                    self.send(&Command::ExtensionUiResponse {
                        id: &id,
                        cancelled: true,
                    })
                    .await?;
                    return Err(AgentError::Process("pi RPC dialog cancelled".into()));
                }
                Frame::Event(_) => {}
                Frame::Response(_) => {
                    return Err(AgentError::Protocol {
                        code: -32020,
                        message: "unexpected pi RPC response".into(),
                    });
                }
            }
        }
    }
    async fn cancel_and_close(&mut self, sink: &dyn EventSink) {
        let id = self.id();
        if self.send(&Command::Abort { id: &id }).await.is_ok() {
            let acknowledged = tokio::time::timeout(DEFAULT_KILL_GRACE, async {
                loop {
                    match wire::read_frame(&mut self.stdout).await {
                        Ok(Frame::Response(r))
                            if r.id.as_deref() == Some(&id) && r.command == "abort" =>
                        {
                            break r.success;
                        }
                        Ok(Frame::Event(Event::AgentSettled)) | Err(_) => break false,
                        _ => {}
                    }
                }
            })
            .await
            .unwrap_or(false);
            if acknowledged {
                let _ = sink
                    .emit(AgentEvent::Warning("pi RPC abort acknowledged".into()))
                    .await;
            }
        }
        let _ = self.close().await;
    }
}
impl Executor for ConfinedPiExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            if config.vendor != Vendor::PiRpc
                || config.protocol_version != AGENT_PROTOCOL_VERSION
                || config.vendor_session_id.is_some()
                || config.executable.is_some()
                || config
                    .working_dir
                    .as_ref()
                    .is_some_and(|cwd| cwd != &self.cwd)
                || config.system_prompt.is_some()
                || config.base_url.is_some()
                || config.provider_name.is_some()
                || config.api_key_env.is_some()
                || config.effort.is_some()
                || config.web_search
                || config.tool_policy_preset.is_some()
                || config.permissions != PermissionMode::None
                || !config.mcp_servers.is_empty()
                || config.cursor_api.is_some()
                || config.codex_auth_coordination != Default::default()
                || config.retry
                    != (crate::core::RetryPolicy {
                        max_attempts: 1,
                        initial_delay_ms: 0,
                        max_delay_ms: 0,
                    })
            {
                return Err(AgentError::InvalidParams(
                    "unsupported pi RPC session options".into(),
                ));
            }
            let tools = match config.arguments.as_slice() {
                [] => BTreeSet::new(),
                [flag, names] if flag == "--tools" => names.split(',').map(str::to_owned).collect(),
                _ => {
                    return Err(AgentError::InvalidParams(
                        "unsupported pi RPC arguments".into(),
                    ));
                }
            };
            let request = PiLaunchRequest {
                launcher: self.launcher.clone(),
                working_dir: self.cwd.clone(),
                model: config.model.unwrap_or_else(|| "pi".into()),
                tools,
                credential: config.extra_env,
            };
            let plan = admit(&self.grant, &request)
                .map_err(|e| AgentError::InvalidParams(e.to_string()))?;
            let executable = plan
                .launcher
                .to_str()
                .ok_or_else(|| AgentError::InvalidParams("invalid pi launcher".into()))?;
            let (mut child, pgid) = spawn_piped_group(
                executable,
                &plan.argv,
                Some(&plan.working_dir),
                &EnvMap::new(),
                &plan.env,
            )
            .map_err(|_| AgentError::Process("pi RPC launcher failed".into()))?;
            let stdin = child
                .stdin
                .take()
                .ok_or_else(|| AgentError::Process("missing pi stdin".into()))?;
            let stdout = child
                .stdout
                .take()
                .ok_or_else(|| AgentError::Process("missing pi stdout".into()))?;
            let mut stderr = child
                .stderr
                .take()
                .ok_or_else(|| AgentError::Process("missing pi stderr".into()))?;
            let stderr = tokio::spawn(async move {
                let mut bytes = [0u8; 4096];
                while matches!(stderr.read(&mut bytes).await, Ok(n) if n > 0) {}
            });
            let mut session = PiSession {
                child,
                stdin: Some(stdin),
                stdout: BufReader::new(stdout),
                stderr,
                pgid,
                clock: self.clock.clone(),
                sequence: 0,
                prompted: false,
                unknown_events: 0,
            };
            let setup = async {
                let id = session.id();
                session.send(&Command::GetState { id: &id }).await?;
                session.response(&id, "get_state").await?;
                if let Some(model) = &plan.model {
                    let id = session.id();
                    session
                        .send(&Command::SetModel {
                            id: &id,
                            provider: "openrouter",
                            model_id: model,
                        })
                        .await?;
                    session.response(&id, "set_model").await?;
                }
                Ok::<(), AgentError>(())
            };
            match tokio::time::timeout(TIMEOUT, setup).await {
                Ok(Ok(())) => Ok(Box::new(session) as Box<dyn Session>),
                result => {
                    let _ = session.close().await;
                    Err(match result {
                        Ok(Err(e)) => e,
                        _ => AgentError::Process("pi RPC initialization timed out".into()),
                    })
                }
            }
        })
    }
}
impl Session for PiSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            if self.prompted
                || self.stdin.is_none()
                || !input.images.is_empty()
                || input.output_schema.is_some()
                || input.model_override.is_some()
                || input.effort_override.is_some()
                || input.prompt.len() > TEXT_LIMIT
            {
                return Err(AgentError::InvalidParams(
                    "unsupported pi RPC prompt options".into(),
                ));
            }
            self.prompted = true;
            let id = self.id();
            self.send(&Command::Prompt {
                id: &id,
                message: &input.prompt,
            })
            .await?;
            let operation = async {
                let mut text = String::new();
                let mut accepted = false;
                let mut settled = false;
                let mut retry_pending = false;
                let mut final_error: Option<serde_json::Value> = None;
                let mut usage = None;
                loop {
                    match wire::read_frame(&mut self.stdout).await? {
                        Frame::Response(r)
                            if r.id.as_deref() == Some(&id)
                                && r.command == "prompt"
                                && !accepted =>
                        {
                            if !r.success {
                                return Err(AgentError::Process("pi RPC prompt rejected".into()));
                            }
                            match r
                                .data
                                .as_ref()
                                .and_then(|v| v.get("disposition"))
                                .and_then(|v| v.as_str())
                            {
                                Some("handled") => return Ok((text, "handled", usage)),
                                Some("started") => accepted = true,
                                _ => {
                                    return Err(AgentError::Protocol {
                                        code: -32020,
                                        message: "invalid pi prompt disposition".into(),
                                    });
                                }
                            }
                        }
                        Frame::Response(_) => {
                            return Err(AgentError::Protocol {
                                code: -32020,
                                message: "unexpected pi RPC response".into(),
                            });
                        }
                        Frame::Event(Event::MessageUpdate {
                            assistant_message_event: AssistantEvent::TextDelta { delta },
                        }) => {
                            if text.len().saturating_add(delta.len()) > TEXT_LIMIT {
                                return Err(AgentError::Process(
                                    "pi RPC text limit exceeded".into(),
                                ));
                            }
                            text.push_str(&delta);
                            sink.emit(AgentEvent::TextDelta(delta)).await?;
                        }
                        Frame::Event(Event::AgentSettled) => settled = true,
                        Frame::Event(
                            Event::Error
                            | Event::MessageUpdate {
                                assistant_message_event: AssistantEvent::Error,
                            },
                        ) => {
                            final_error = Some(serde_json::json!({}));
                        }
                        Frame::Event(Event::ExtensionUiRequest { id, .. }) => {
                            self.send(&Command::ExtensionUiResponse {
                                id: &id,
                                cancelled: true,
                            })
                            .await?;
                            sink.emit(AgentEvent::Warning("pi RPC dialog cancelled".into()))
                                .await?;
                            return Err(AgentError::Process("pi RPC dialog cancelled".into()));
                        }
                        Frame::Event(Event::MessageEnd { message }) => {
                            observe_message(&message, &mut final_error, &mut usage);
                        }
                        Frame::Event(Event::AgentEnd { messages }) => {
                            if let Some(message) = messages.iter().rev().find(|m| {
                                m.get("role").and_then(|v| v.as_str()) == Some("assistant")
                            }) {
                                observe_message(message, &mut final_error, &mut usage);
                            }
                        }
                        Frame::Event(Event::AutoRetryStart) => retry_pending = true,
                        Frame::Event(Event::AutoRetryEnd { success }) => {
                            retry_pending = false;
                            if !success {
                                return Err(provider_error(final_error.as_ref()));
                            }
                        }
                        Frame::Event(Event::Unknown) => self.unknown_events += 1,
                        Frame::Event(_) => {}
                    }
                    if accepted && settled && !retry_pending {
                        if let Some(message) = final_error.as_ref() {
                            return Err(provider_error(Some(message)));
                        }
                        if self.unknown_events > 0 {
                            sink.emit(AgentEvent::Warning(format!(
                                "pi RPC ignored {} unknown events",
                                self.unknown_events
                            )))
                            .await?;
                        }
                        return Ok((text, "end_turn", usage));
                    }
                }
            };
            let result = tokio::select! {
                biased;
                _ = cancel.cancelled() => Err(AgentError::Cancelled),
                result = tokio::time::timeout(TIMEOUT, operation) => result.unwrap_or_else(|_| Err(AgentError::Process("pi RPC prompt timed out".into()))),
            };
            match result {
                Ok((text, stop, usage)) => Ok(TurnResult {
                    result_text: text,
                    vendor_session_id: None,
                    usage,
                    stop_reason: stop.into(),
                }),
                Err(e) => {
                    if matches!(e, AgentError::Cancelled) {
                        self.cancel_and_close(sink).await;
                    } else {
                        let _ = self.close().await;
                    }
                    Err(e)
                }
            }
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            let id = self.id();
            self.send(&Command::Abort { id: &id }).await
        })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        None
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.stdin.take();
            let _ = tokio::time::timeout(Duration::from_millis(100), self.child.wait()).await;
            if let Some(pgid) = self.pgid {
                terminate_process_group(pgid, DEFAULT_KILL_GRACE, self.clock.as_ref()).await;
                let _ = self.child.kill().await;
                let _ = self.child.wait().await;
                self.pgid = None;
            }
            self.stderr.abort();
            Ok(())
        })
    }
}
impl Drop for PiSession {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(pid) = self
            .pgid
            .and_then(|id| i32::try_from(id).ok())
            .and_then(rustix::process::Pid::from_raw)
        {
            let _ = rustix::process::kill_process_group(pid, rustix::process::Signal::KILL);
        }
        let _ = self.child.start_kill();
        self.stderr.abort();
    }
}

fn observe_message(
    message: &serde_json::Value,
    error: &mut Option<serde_json::Value>,
    usage: &mut Option<Usage>,
) {
    if message.get("role").and_then(|v| v.as_str()) != Some("assistant") {
        return;
    }
    if let Some(reason) = message.get("stopReason").and_then(|v| v.as_str()) {
        if reason == "error" {
            *error = Some(message.clone());
        } else {
            *error = None;
        }
    }
    if let Some(value) = message.get("usage") {
        let cost = value
            .pointer("/cost/total")
            .and_then(|v| v.as_f64())
            .filter(|v| v.is_finite() && *v >= 0.0);
        *usage = Some(Usage {
            input_tokens: value.get("input").and_then(|v| v.as_u64()),
            output_tokens: value.get("output").and_then(|v| v.as_u64()),
            total_tokens: value.get("totalTokens").and_then(|v| v.as_u64()),
            cost_usd: cost,
            ..Usage::default()
        });
    }
}

fn provider_error(message: Option<&serde_json::Value>) -> AgentError {
    let raw = message
        .and_then(|v| v.get("errorMessage"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let status = raw
        .get(..3)
        .and_then(|v| v.parse::<u16>().ok())
        .filter(|v| (400..=599).contains(v));
    // Only fixed provider codes are emitted: arbitrary upstream strings may contain credentials.
    let code = ["tpm_rate_limit_exceeded", "rate_limit_exceeded"]
        .into_iter()
        .find(|code| raw.contains(code));
    let mut safe = String::from("pi RPC provider error");
    if let Some(status) = status {
        safe.push_str(&format!(" status={status}"));
    }
    if let Some(code) = code {
        safe.push_str(&format!(" provider_error_code={code}"));
    }
    if status == Some(429) {
        safe.push_str(" rate-limited; retryable");
    }
    AgentError::Transport {
        code: i64::from(status.unwrap_or(0)),
        message: safe,
        unknown_outcome: false,
    }
}

#[cfg(test)]
mod usage_tests {
    use super::*;

    #[test]
    fn assistant_message_usage_keeps_the_vendor_total() {
        let (mut error, mut usage) = (None, None);
        observe_message(
            &serde_json::json!({"role":"assistant","usage":{"input":7,"output":3,"totalTokens":42}}),
            &mut error,
            &mut usage,
        );
        assert_eq!(usage.and_then(|usage| usage.total_tokens), Some(42));
    }
}
