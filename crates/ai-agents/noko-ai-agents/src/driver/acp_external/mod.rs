//! ACP client for host-confined Cursor subprocesses.
//!
//! The launcher is supplied by the trusted host and must establish all filesystem,
//! network and process confinement before executing the selected ACP entry point.
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use noko_acp::{
    conn::{AdmissionFuture, Conn, ConnHandler, Disposition, LineObserver, NotificationFuture},
    transport::{StreamTransport, Transport, TransportFuture},
    wire::{Dialect, RequestId, WireMessage, parse_message},
};
use serde_json::{Value, json};
use tokio::{io::AsyncReadExt, process::Child, sync::mpsc, task::JoinHandle};
use tokio_util::sync::CancellationToken;

use crate::{
    core::{
        AgentError, AgentEvent, ChildEnvironment, EnvMap, SessionConfig, TurnInput, TurnResult,
    },
    driver::proc::{DEFAULT_KILL_GRACE, spawn_piped_group, terminate_process_group},
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};

const FRAME_LIMIT: usize = 1024 * 1024;
const TEXT_LIMIT: usize = 4 * 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(120);

/// ACP executable selected by the host.
#[derive(Clone, Copy)]
pub enum AcpBackend {
    Cursor,
    Kiro,
}

/// A host-provisioned executable which confines and launches the chosen backend.
/// It receives `acp` and an optional validated Kiro agent name, with an empty environment. The host is
/// responsible for providing a launcher that enforces the required isolation.
pub struct ConfinedAcpExecutor {
    backend: AcpBackend,
    launcher: PathBuf,
    cwd: PathBuf,
    clock: Arc<dyn noko_clock::Clock>,
}

impl ConfinedAcpExecutor {
    pub fn new(
        backend: AcpBackend,
        launcher: PathBuf,
        cwd: PathBuf,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Result<Self, AgentError> {
        if !launcher.is_absolute() || !cwd.is_absolute() {
            return Err(AgentError::InvalidParams(
                "confined launcher and working directory must be absolute".into(),
            ));
        }
        Ok(Self {
            backend,
            launcher,
            cwd,
            clock,
        })
    }
}

struct Handler {
    updates: mpsc::Sender<Value>,
    overflow: CancellationToken,
    prompt_finished: Arc<AtomicBool>,
    state: Arc<Mutex<RequestState>>,
}

#[derive(Default)]
struct RequestState {
    pending: Vec<RequestId>,
    prompt_id: Option<RequestId>,
}
struct PromptBarrier {
    state: Arc<Mutex<RequestState>>,
    prompt_finished: Arc<AtomicBool>,
    failure: CancellationToken,
}
impl LineObserver for PromptBarrier {
    fn on_line(&self, line: &[u8]) {
        if let WireMessage::Response { id, .. } = parse_message(Dialect::acp(), line) {
            let Ok(mut state) = self.state.lock() else {
                self.failure.cancel();
                return;
            };
            let Some(index) = state.pending.iter().position(|pending| *pending == id) else {
                self.failure.cancel();
                return;
            };
            state.pending.remove(index);
            if state.prompt_id.as_ref() == Some(&id) {
                self.prompt_finished.store(true, Ordering::Release);
            }
        }
    }
}
struct AdmissionTransport {
    inner: Arc<dyn Transport>,
    state: Arc<Mutex<RequestState>>,
    failure: CancellationToken,
}
impl Transport for AdmissionTransport {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        self.inner.read_line()
    }
    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        Box::pin(async move {
            if let WireMessage::Request { id, method, .. } = parse_message(Dialect::acp(), line) {
                let Ok(mut state) = self.state.lock() else {
                    self.failure.cancel();
                    return Err(std::io::Error::other("ACP admission state failed"));
                };
                if method == "session/prompt" {
                    state.prompt_id = Some(id.clone());
                }
                state.pending.push(id);
            }
            self.inner.write_line(line).await
        })
    }
    fn close(&self) -> TransportFuture<'_, ()> {
        self.inner.close()
    }
}
impl ConnHandler for Handler {
    fn on_request<'a>(
        &'a self,
        _: &'a RequestId,
        method: &'a str,
        _: Value,
        _: CancellationToken,
    ) -> AdmissionFuture<'a> {
        Box::pin(async move {
            if method == "session/request_permission" {
                Disposition::Respond(json!({"outcome": {"outcome": "cancelled"}}))
            } else {
                Disposition::Unhandled
            }
        })
    }
    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a> {
        Box::pin(async move {
            let prompt_started = self
                .state
                .lock()
                .map(|state| state.prompt_id.is_some())
                .unwrap_or(false);
            if method == "session/update"
                && prompt_started
                && !self.prompt_finished.load(Ordering::Acquire)
                && self.updates.try_send(params).is_err()
            {
                self.overflow.cancel();
            }
        })
    }
}

struct AcpSession {
    conn: Conn,
    child: Child,
    pgid: Option<u32>,
    stderr: JoinHandle<()>,
    updates: mpsc::Receiver<Value>,
    overflow: CancellationToken,
    id: String,
    clock: Arc<dyn noko_clock::Clock>,
    closed: bool,
    prompted: bool,
}

fn rpc_error(_: noko_acp::wire::AcpError) -> AgentError {
    AgentError::Transport {
        code: -32012,
        message: "ACP request failed".into(),
        unknown_outcome: false,
    }
}

impl Executor for ConfinedAcpExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            let agent_args_allowed = matches!(self.backend, AcpBackend::Kiro)
                && config.arguments.len() == 2
                && config.arguments[0] == "--agent"
                && !config.arguments[1].trim().is_empty()
                && !config.arguments[1].starts_with('-')
                && !config.arguments[1].contains('\0')
                && config.arguments[1].len() <= 1024;
            if (!config.arguments.is_empty() && !agent_args_allowed)
                || !config
                    .extra_env
                    .iter_exposed()
                    .collect::<Vec<_>>()
                    .is_empty()
                || !config.mcp_servers.is_empty()
                || config.base_url.is_some()
                || config.provider_name.is_some()
                || config.api_key_env.is_some()
                || config.web_search
                || config.vendor_session_id.is_some()
                || config.effort.is_some()
                || config.system_prompt.is_some()
                || config
                    .working_dir
                    .as_ref()
                    .is_some_and(|cwd| cwd != &self.cwd)
                || config.executable.is_some()
                || config.tool_policy_preset.is_some()
                || config.permissions != crate::core::PermissionMode::None
                || config.cursor_api.is_some()
                || config.codex_auth_coordination != crate::core::AuthCoordinationPolicy::default()
                || config.retry
                    != (crate::core::RetryPolicy {
                        max_attempts: 1,
                        initial_delay_ms: 0,
                        max_delay_ms: 0,
                    })
            {
                return Err(AgentError::InvalidParams(
                    "unsupported ACP session options".into(),
                ));
            }
            if !matches!(
                (self.backend, config.vendor),
                (AcpBackend::Cursor, crate::core::Vendor::CursorAcp)
                    | (AcpBackend::Kiro, crate::core::Vendor::KiroAcp)
            ) || config.protocol_version != crate::core::AGENT_PROTOCOL_VERSION
            {
                return Err(AgentError::InvalidParams("ACP backend mismatch".into()));
            }
            let executable = self
                .launcher
                .to_str()
                .ok_or_else(|| AgentError::InvalidParams("invalid launcher path".into()))?;
            let mut argv = vec!["acp".into()];
            argv.extend(config.arguments.iter().cloned());
            let (mut child, pgid) = spawn_piped_group(
                executable,
                &argv,
                Some(&self.cwd),
                &EnvMap::new(),
                &ChildEnvironment::new(),
            )
            .map_err(|_| AgentError::Process("ACP launcher failed".into()))?;
            let stdout = child
                .stdout
                .take()
                .ok_or_else(|| AgentError::Process("missing stdout".into()))?;
            let stdin = child
                .stdin
                .take()
                .ok_or_else(|| AgentError::Process("missing stdin".into()))?;
            let mut stderr = child
                .stderr
                .take()
                .ok_or_else(|| AgentError::Process("missing stderr".into()))?;
            let stderr = tokio::spawn(async move {
                let mut buf = [0u8; 4096];
                while matches!(stderr.read(&mut buf).await, Ok(n) if n > 0) {}
            });
            let (tx, updates) = mpsc::channel(128);
            let overflow = CancellationToken::new();
            let prompt_finished = Arc::new(AtomicBool::new(false));
            let state = Arc::new(Mutex::new(RequestState::default()));
            let transport = AdmissionTransport {
                inner: Arc::new(StreamTransport::new(stdout, stdin, FRAME_LIMIT)),
                state: state.clone(),
                failure: overflow.clone(),
            };
            let conn = Conn::new(
                Arc::new(transport),
                Dialect::acp(),
                Arc::new(Handler {
                    updates: tx,
                    overflow: overflow.clone(),
                    prompt_finished: prompt_finished.clone(),
                    state: state.clone(),
                }),
                Some(Arc::new(PromptBarrier {
                    state,
                    prompt_finished,
                    failure: overflow.clone(),
                })),
            );
            let mut session = AcpSession {
                conn,
                child,
                pgid,
                stderr,
                updates,
                overflow,
                id: String::new(),
                clock: self.clock.clone(),
                closed: false,
                prompted: false,
            };
            let setup = async {
                let token = CancellationToken::new();
                let init = session.conn.call(&token, "initialize", json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "noko", "version": env!("CARGO_PKG_VERSION")}})).await.map_err(rpc_error)?;
                if init.get("protocolVersion").and_then(Value::as_u64) != Some(1) {
                    return Err(AgentError::InvalidParams(
                        "unsupported ACP protocol version".into(),
                    ));
                }
                let result = session
                    .conn
                    .call(
                        &token,
                        "session/new",
                        json!({"cwd": self.cwd, "mcpServers": []}),
                    )
                    .await
                    .map_err(rpc_error)?;
                let id = result
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty() && id.len() <= 1024)
                    .ok_or_else(|| AgentError::Process("invalid ACP session id".into()))?;
                if let Some(model) = &config.model {
                    if model.trim().is_empty() {
                        return Err(AgentError::InvalidParams("invalid ACP model".into()));
                    }
                    let backend = match self.backend {
                        AcpBackend::Cursor => noko_modelcatalog::ExecutionBackend::CursorAcp,
                        AcpBackend::Kiro => noko_modelcatalog::ExecutionBackend::KiroAcp,
                    };
                    let model_selection = result.get("models").is_some_and(Value::is_object);
                    if Some(model.as_str()) != backend.acp_default_model() && model_selection {
                        let response = session
                            .conn
                            .call(
                                &token,
                                "session/set_model",
                                json!({"sessionId": id, "modelId": model}),
                            )
                            .await
                            .map_err(rpc_error)?;
                        if !response.is_object() {
                            return Err(AgentError::Process("invalid ACP model response".into()));
                        }
                    }
                }
                Ok::<_, AgentError>(id.to_owned())
            };
            let setup_result = tokio::select! {
                biased;
                _ = session.overflow.cancelled() => Err(AgentError::Process("ACP protocol error during initialization".into())),
                result = tokio::time::timeout(TIMEOUT, setup) => match result {
                    Ok(result) => result,
                    Err(_) => Err(AgentError::Process("ACP initialization timed out".into())),
                },
            };
            match setup_result {
                Ok(id) if !session.overflow.is_cancelled() => {
                    session.id = id;
                    Ok(Box::new(session) as Box<dyn Session>)
                }
                result => {
                    let _ = session.close().await;
                    Err(result.err().unwrap_or_else(|| {
                        AgentError::Process("ACP protocol error during initialization".into())
                    }))
                }
            }
        })
    }
}

impl Session for AcpSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            if self.closed
                || self.prompted
                || !input.images.is_empty()
                || input.output_schema.is_some()
                || input.model_override.is_some()
                || input.effort_override.is_some()
                || input.prompt.len() > TEXT_LIMIT
            {
                return Err(AgentError::InvalidParams(
                    "unsupported ACP prompt options".into(),
                ));
            }
            // ACP updates lack turn identifiers. Fence subsequent prompts so a late
            // update cannot be attributed to a later turn.
            self.prompted = true;
            let result_and_text = {
                let call_cancel = CancellationToken::new();
                let call = self.conn.call(&call_cancel, "session/prompt", json!({"sessionId": self.id, "prompt": [{"type": "text", "text": input.prompt}]}));
                tokio::pin!(call);
                let mut text = String::new();
                let deadline = tokio::time::sleep(TIMEOUT);
                tokio::pin!(deadline);
                let mut prompt_reply = None;
                let result = loop {
                    // Notifications are queued before the response by the connection reader,
                    // but the response may become ready after recv was polled. Drain them first.
                    if self.updates.is_empty()
                        && let Some(reply) = prompt_reply.take()
                    {
                        break reply;
                    }
                    tokio::select! {
                        biased;
                        _ = cancel.cancelled() => break Err(AgentError::Cancelled),
                        _ = self.overflow.cancelled() => break Err(AgentError::Process("ACP protocol error or update limit exceeded".into())),
                        _ = &mut deadline => break Err(AgentError::Process("ACP prompt timed out".into())),
                        update = self.updates.recv() => {
                            let Some(update) = update else { break Err(AgentError::Process("ACP update channel closed".into())); };
                            if update.get("sessionId").and_then(Value::as_str) != Some(&self.id) { break Err(AgentError::Process("ACP session mismatch".into())); }
                            if update.pointer("/update/sessionUpdate").and_then(Value::as_str) == Some("agent_message_chunk")
                                && let Some(chunk) = update.pointer("/update/content/text").and_then(Value::as_str) {
                                    if text.len().saturating_add(chunk.len()) > TEXT_LIMIT { break Err(AgentError::Process("ACP text limit exceeded".into())); }
                                    text.push_str(chunk);
                                    tokio::select! {
                                        _ = cancel.cancelled() => break Err(AgentError::Cancelled),
                                        _ = &mut deadline => break Err(AgentError::Process("ACP prompt timed out".into())),
                                        emitted = sink.emit(AgentEvent::TextDelta(chunk.into())) => if let Err(e) = emitted { break Err(e); },
                                    }
                            }
                        }
                        reply = &mut call, if prompt_reply.is_none() => prompt_reply = Some(reply.map_err(rpc_error)),
                    }
                };
                if result.is_err() {
                    let _ = self
                        .conn
                        .notify("session/cancel", json!({"sessionId": self.id}));
                }
                result.map(|reply| (reply, text))
            };
            let (reply, text) = match result_and_text {
                Ok(value) => value,
                Err(error) => {
                    let _ = self.close().await;
                    return Err(error);
                }
            };
            let stop_reason = match reply.get("stopReason").and_then(Value::as_str) {
                Some(
                    reason @ ("end_turn" | "max_tokens" | "max_turn_requests" | "refusal"
                    | "cancelled"),
                ) => reason,
                _ => {
                    let _ = self.close().await;
                    return Err(AgentError::Process("invalid ACP stop reason".into()));
                }
            };
            Ok(TurnResult {
                result_text: text,
                vendor_session_id: Some(self.id.clone()),
                usage: None,
                stop_reason: stop_reason.into(),
            })
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.conn
                .notify("session/cancel", json!({"sessionId": self.id}))
                .map_err(rpc_error)
        })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        Some(&self.id)
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            if !self.closed {
                self.closed = true;
                let _ = tokio::time::timeout(DEFAULT_KILL_GRACE, self.conn.close()).await;
            }
            // Retain group custody across every await: cancellation of close must
            // leave Drop (or a later close) able to kill the entire group.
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

impl Drop for AcpSession {
    fn drop(&mut self) {
        // Drop cannot await graceful shutdown; kill the owned process group.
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
