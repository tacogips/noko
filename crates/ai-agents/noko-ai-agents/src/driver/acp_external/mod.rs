//! ACP client for host-confined Cursor subprocesses.
//!
//! The launcher is supplied by the trusted host and must establish all filesystem,
//! network and process confinement before executing the selected ACP entry point.
pub mod handoff;
pub mod opencode;
mod setup;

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
        Usage,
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
    OpenCode,
}

/// Freshly render a validated host sandbox and report whether workspace writes are denied.
pub type SeatbeltProfile = Arc<dyn Fn() -> Result<(String, bool), AgentError> + Send + Sync>;

/// A host-provisioned executable which confines and launches the chosen backend.
/// It receives `acp` and an optional validated Kiro agent name, with an empty environment. The host is
/// responsible for providing a launcher that enforces the required isolation.
pub struct ConfinedAcpExecutor {
    backend: AcpBackend,
    launcher: PathBuf,
    cwd: PathBuf,
    opencode_allowed_model: Option<String>,
    seatbelt_profile: Option<SeatbeltProfile>,
    clock: Arc<dyn noko_clock::Clock>,
    token_limit: Option<u64>,
    handoff_registrar: Option<Arc<dyn handoff::HandoffRegistrar>>,
}

impl ConfinedAcpExecutor {
    /// Attach a host-owned registrar carrying the validated handoff policy.
    pub fn with_handoff_registrar(mut self, registrar: Arc<dyn handoff::HandoffRegistrar>) -> Self {
        self.handoff_registrar = Some(registrar);
        self
    }
    /// Require reported cumulative token usage and cancel when the reservation is exhausted.
    pub fn with_token_limit(mut self, token_limit: u64) -> Self {
        self.token_limit = Some(token_limit);
        self
    }

    /// Wrap the ACP launcher in a host-validated Seatbelt profile.
    /// The boolean must be derived from the same freshly validated policy used
    /// to render the profile and is true only when writes are confined to isolated runtime state.
    pub fn with_seatbelt_profile(mut self, profile: SeatbeltProfile) -> Self {
        self.seatbelt_profile = Some(profile);
        self
    }

    /// Grants one catalog-approved OpenCode model to this executor.
    pub fn with_opencode_allowed_model(mut self, model: String) -> Self {
        self.opencode_allowed_model = Some(model);
        self
    }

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
            opencode_allowed_model: None,
            seatbelt_profile: None,
            clock,
            token_limit: None,
            handoff_registrar: None,
        })
    }
}

enum Update {
    Notification(Value),
    Denied {
        tool_name: String,
        request_id: Value,
    },
}

struct Handler {
    updates: mpsc::Sender<Update>,
    overflow: CancellationToken,
    prompt_finished: Arc<AtomicBool>,
    state: Arc<Mutex<RequestState>>,
    client: Arc<dyn ClientHandle>,
    permission_mode: crate::core::PermissionMode,
    shell_readonly: bool,
    session_id: Arc<Mutex<String>>,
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
fn accepts_readonly_preset(has_readonly_profile: bool) -> Result<(), AgentError> {
    if has_readonly_profile {
        Ok(())
    } else {
        Err(AgentError::InvalidParams(
            "read-only ACP requires a read-only sandbox".into(),
        ))
    }
}

fn readonly_permission(params: &Value) -> bool {
    matches!(
        params.pointer("/toolCall/kind").and_then(Value::as_str),
        Some("read" | "search" | "execute")
    )
}

impl ConnHandler for Handler {
    fn on_request<'a>(
        &'a self,
        id: &'a RequestId,
        method: &'a str,
        params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a> {
        Box::pin(async move {
            if method == "session/request_permission" {
                let valid_session = self.session_id.lock().ok().is_some_and(|id| {
                    !id.is_empty()
                        && params.get("sessionId").and_then(Value::as_str) == Some(id.as_str())
                });
                let active = self
                    .state
                    .lock()
                    .ok()
                    .is_some_and(|state| state.prompt_id.is_some())
                    && !self.prompt_finished.load(Ordering::Acquire);
                let response = if self.permission_mode == crate::core::PermissionMode::Ask
                    && valid_session
                    && active
                    && (!self.shell_readonly || readonly_permission(&params))
                {
                    opencode::permission(&self.client, params.clone(), cancel).await
                } else {
                    json!({"outcome": {"outcome": "cancelled"}})
                };
                let selected = response
                    .pointer("/outcome/optionId")
                    .and_then(Value::as_str);
                let rejected = selected.is_none()
                    || params
                        .get("options")
                        .and_then(Value::as_array)
                        .is_some_and(|options| {
                            options.iter().any(|option| {
                                option.get("optionId").and_then(Value::as_str) == selected
                                    && matches!(
                                        option.get("kind").and_then(Value::as_str),
                                        Some("reject_once" | "reject_always")
                                    )
                            })
                        });
                if active && valid_session && rejected {
                    // Titles can contain command arguments; only retain an ACP
                    // tool kind from the protocol's fixed vocabulary.
                    let tool_name = params
                        .pointer("/toolCall/kind")
                        .and_then(Value::as_str)
                        .filter(|kind| {
                            matches!(
                                *kind,
                                "read"
                                    | "edit"
                                    | "delete"
                                    | "move"
                                    | "search"
                                    | "execute"
                                    | "think"
                                    | "fetch"
                                    | "switch_mode"
                                    | "other"
                            )
                        })
                        .unwrap_or("unknown")
                        .to_owned();
                    let request_id = serde_json::to_value(id).unwrap_or(Value::Null);
                    if self
                        .updates
                        .try_send(Update::Denied {
                            tool_name,
                            request_id,
                        })
                        .is_err()
                    {
                        self.overflow.cancel();
                    }
                }
                Disposition::Respond(response)
            } else if method == "session/request_question" {
                let valid_session = self.session_id.lock().ok().is_some_and(|id| {
                    !id.is_empty()
                        && params.get("sessionId").and_then(Value::as_str) == Some(id.as_str())
                });
                let active = self
                    .state
                    .lock()
                    .ok()
                    .is_some_and(|state| state.prompt_id.is_some())
                    && !self.prompt_finished.load(Ordering::Acquire);
                let prompt = params.get("prompt").and_then(Value::as_str);
                let options = params
                    .get("options")
                    .and_then(Value::as_array)
                    .map(|values| {
                        values
                            .iter()
                            .filter_map(Value::as_str)
                            .map(str::to_owned)
                            .collect()
                    })
                    .unwrap_or_default();
                if self.permission_mode == crate::core::PermissionMode::Ask
                    && valid_session
                    && active
                    && let Some(prompt) = prompt
                {
                    if let Some(answer) = self
                        .client
                        .request_question(cancel, prompt.to_owned(), options)
                        .await
                    {
                        Disposition::Respond(json!({"answer":answer}))
                    } else {
                        Disposition::Reject(noko_acp::wire::AcpError::new(
                            noko_acp::wire::ErrorCode::RequestCancelled,
                            "question cancelled",
                        ))
                    }
                } else {
                    Disposition::Reject(noko_acp::wire::AcpError::new(
                        noko_acp::wire::ErrorCode::InvalidParams,
                        "invalid question",
                    ))
                }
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
                && self.updates.try_send(Update::Notification(params)).is_err()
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
    updates: mpsc::Receiver<Update>,
    overflow: CancellationToken,
    id: String,
    model: Option<String>,
    clock: Arc<dyn noko_clock::Clock>,
    closed: bool,
    prompted: bool,
    token_limit: Option<u64>,
    handoff: handoff::HandoffQueue,
    registration: Option<Box<dyn Send + Sync>>,
}

// Only explicit cumulative token counts are spend. ACP usage_update's `used`
// is context occupancy and must never be used as a budget meter.
fn cumulative_usage(value: Option<&Value>) -> Result<Option<Usage>, AgentError> {
    let Some(value) = value else { return Ok(None) };
    let input = value.get("inputTokens").and_then(Value::as_u64);
    let output = value.get("outputTokens").and_then(Value::as_u64);
    match (input, output) {
        (Some(input), Some(output)) if input.checked_add(output).is_some() => Ok(Some(Usage {
            input_tokens: Some(input),
            output_tokens: Some(output),
            total_tokens: value.get("totalTokens").and_then(Value::as_u64),
            ..Usage::default()
        })),
        _ => Err(AgentError::Process(
            "invalid ACP cumulative token usage".into(),
        )),
    }
}

fn usage_total(usage: &Usage) -> u64 {
    usage.total_tokens.unwrap_or_else(|| {
        usage
            .input_tokens
            .unwrap_or_default()
            .saturating_add(usage.output_tokens.unwrap_or_default())
    })
}

fn usage_decreased(previous: &Usage, current: &Usage) -> bool {
    current.input_tokens < previous.input_tokens
        || current.output_tokens < previous.output_tokens
        || current.total_tokens < previous.total_tokens
        || usage_total(current) < usage_total(previous)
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
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            let (sandbox_mode, arguments) = match config.arguments.as_slice() {
                [flag, mode, rest @ ..]
                    if flag == "--sandbox"
                        && matches!(mode.as_str(), "read-only" | "workspace-write") =>
                {
                    (Some(mode.as_str()), rest)
                }
                args => (None, args),
            };
            let agent_args_allowed = matches!(self.backend, AcpBackend::Kiro)
                && arguments.len() == 2
                && arguments[0] == "--agent"
                && !arguments[1].trim().is_empty()
                && !arguments[1].starts_with('-')
                && !arguments[1].contains('\0')
                && arguments[1].len() <= 1024;
            if (!arguments.is_empty() && !agent_args_allowed)
                || (sandbox_mode.is_some() && self.seatbelt_profile.is_none())
                || config.extra_env.iter_exposed().any(|(key, _)| {
                    !matches!(self.backend, AcpBackend::OpenCode) || key != "OPENROUTER_API_KEY"
                })
                || !config.mcp_servers.is_empty()
                || config.base_url.is_some()
                || config.provider_name.is_some()
                || config.api_key_env.is_some()
                || config.web_search
                || config.vendor_session_id.as_deref().is_some_and(|id| {
                    matches!(self.backend, AcpBackend::OpenCode) || !setup::valid_session_id(id)
                })
                || config.effort.is_some()
                || config.system_prompt.is_some()
                || config
                    .working_dir
                    .as_ref()
                    .is_some_and(|cwd| cwd != &self.cwd)
                || config.executable.is_some()
                || config.tool_policy_preset.is_some_and(|preset| {
                    preset != crate::core::ToolPolicyPreset::ShellReadonly
                        || !crate::policy::supports_preset(config.vendor, preset)
                        || self.seatbelt_profile.is_none()
                })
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
                    | (AcpBackend::OpenCode, crate::core::Vendor::OpenCodeAcp)
            ) || config.protocol_version != crate::core::AGENT_PROTOCOL_VERSION
            {
                return Err(AgentError::InvalidParams("ACP backend mismatch".into()));
            }
            if matches!(self.backend, AcpBackend::OpenCode)
                && let Some(model) = config.model.as_deref()
            {
                let default = noko_modelcatalog::ExecutionBackend::OpenCodeAcp.acp_default_model();
                if !opencode::model_admitted(model, default, self.opencode_allowed_model.as_deref())
                {
                    return Err(AgentError::InvalidParams(
                        "OpenCode ACP model is not granted".into(),
                    ));
                }
            }
            let executable = self
                .launcher
                .to_str()
                .ok_or_else(|| AgentError::InvalidParams("invalid launcher path".into()))?;
            let mut argv = vec!["acp".into()];
            argv.extend(arguments.iter().cloned());
            let child_env = if matches!(self.backend, AcpBackend::OpenCode) {
                opencode::environment(
                    config.model.as_deref(),
                    noko_modelcatalog::ExecutionBackend::OpenCodeAcp.acp_default_model(),
                    &config.extra_env,
                )
            } else {
                ChildEnvironment::new()
            };
            let shell_readonly =
                config.tool_policy_preset == Some(crate::core::ToolPolicyPreset::ShellReadonly);
            let mut confined_argv = Vec::new();
            let program = if let Some(profile) = &self.seatbelt_profile {
                let (profile, workspace_readonly) = profile()?;
                if shell_readonly || sandbox_mode == Some("read-only") {
                    accepts_readonly_preset(workspace_readonly)?;
                }
                confined_argv.extend(["-p".to_owned(), profile, executable.to_owned()]);
                confined_argv.extend(argv);
                "/usr/bin/sandbox-exec"
            } else {
                confined_argv = argv;
                executable
            };
            let (mut child, pgid) = spawn_piped_group(
                program,
                &confined_argv,
                Some(&self.cwd),
                &EnvMap::new(),
                &child_env,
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
            let session_id = Arc::new(Mutex::new(String::new()));
            let conn = Conn::new(
                Arc::new(transport),
                Dialect::acp(),
                Arc::new(Handler {
                    updates: tx,
                    overflow: overflow.clone(),
                    prompt_finished: prompt_finished.clone(),
                    state: state.clone(),
                    client,
                    permission_mode: config.permissions,
                    shell_readonly,
                    session_id: session_id.clone(),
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
                model: config.model.clone(),
                clock: self.clock.clone(),
                closed: false,
                prompted: false,
                token_limit: self.token_limit,
                handoff: handoff::HandoffQueue::default(),
                registration: None,
            };
            let setup = setup::establish(
                &session.conn,
                setup::Request {
                    backend: self.backend,
                    cwd: &self.cwd,
                    model: config.model.as_deref(),
                    resume: config.vendor_session_id.as_deref(),
                },
            );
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
                    if let Ok(mut stored) = session_id.lock() {
                        *stored = id.clone();
                    }
                    session.id = id;
                    if let Some(registrar) = &self.handoff_registrar {
                        match registrar
                            .register(&session.id, self.backend, session.handoff.clone())
                            .await
                        {
                            Ok(guard) => session.registration = Some(guard),
                            Err(error) => {
                                let _ = session.close().await;
                                return Err(error);
                            }
                        }
                    }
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
                || input
                    .model_override
                    .as_ref()
                    .is_some_and(|model| Some(model) != self.model.as_ref())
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
            let pending = self
                .handoff
                .start(TEXT_LIMIT.checked_sub(input.prompt.len().saturating_add(2)))
                .map_err(|_| AgentError::Process("ACP handoff queue unavailable".into()))?;
            let mut prompt = input.prompt;
            let completion = if let Some((text, completion)) = pending {
                prompt.push_str("\n\n");
                prompt.push_str(&text);
                Some(completion)
            } else {
                None
            };
            let result_and_text = {
                let call_cancel = CancellationToken::new();
                let call = self.conn.call(
                    &call_cancel,
                    "session/prompt",
                    json!({"sessionId": self.id, "prompt": [{"type": "text", "text": prompt}]}),
                );
                tokio::pin!(call);
                let mut text = String::new();
                let mut usage: Option<Usage> = None;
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
                            let update = match update {
                                Update::Notification(update) => update,
                                Update::Denied { tool_name, request_id } => {
                                    if let Err(error) = sink.emit(AgentEvent::PermissionDenied { tool_name, request_id }).await { break Err(error); }
                                    continue;
                                }
                            };
                            if update.get("sessionId").and_then(Value::as_str) != Some(&self.id) { break Err(AgentError::Process("ACP session mismatch".into())); }
                            let reported = match cumulative_usage(update.pointer("/update/usage")) {
                                Ok(value) => value,
                                Err(_) if self.token_limit.is_none() => None,
                                Err(error) => break Err(error),
                            };
                            if let Some(reported) = reported {
                                if usage.as_ref().is_some_and(|previous| usage_decreased(previous, &reported)) {
                                    break Err(AgentError::Process("ACP cumulative usage decreased".into()));
                                }
                                if self.token_limit.is_some_and(|limit| usage_total(&reported) >= limit) {
                                    break Err(AgentError::Process("ACP token budget exhausted".into()));
                                }
                                usage = Some(reported);
                            }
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
                result.map(|reply| (reply, text, usage))
            };
            let (reply, text, mut usage) = match result_and_text {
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
            let reported = match cumulative_usage(reply.get("usage")) {
                Ok(value) => value,
                Err(_) if self.token_limit.is_none() => None,
                Err(error) => {
                    let _ = self.close().await;
                    return Err(error);
                }
            };
            if let Some(reported) = reported {
                if usage
                    .as_ref()
                    .is_some_and(|previous| usage_decreased(previous, &reported))
                {
                    let _ = self.close().await;
                    return Err(AgentError::Process("ACP cumulative usage decreased".into()));
                }
                usage = Some(reported);
            }
            if let Some(limit) = self.token_limit
                && (stop_reason == "max_tokens"
                    || usage.as_ref().is_none_or(|u| usage_total(u) >= limit))
            {
                let _ = self.close().await;
                return Err(AgentError::Process(
                    "ACP token budget exhausted or usage unavailable".into(),
                ));
            }
            if stop_reason != "cancelled"
                && let Some(completion) = completion
            {
                let _ = completion.send(Ok(()));
            }
            Ok(TurnResult {
                result_text: text,
                vendor_session_id: Some(self.id.clone()),
                usage,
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
            self.handoff.close();
            self.registration.take();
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
        self.handoff.close();
        self.registration.take();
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

#[cfg(test)]
mod readonly_tests {
    use super::*;

    #[test]
    fn readonly_preset_requires_readonly_profile() {
        assert!(accepts_readonly_preset(true).is_ok());
        assert!(accepts_readonly_preset(false).is_err());
    }

    #[test]
    fn readonly_permission_fails_closed_for_mutation() {
        for kind in ["edit", "delete", "write", "other"] {
            assert!(!readonly_permission(&json!({"toolCall": {"kind": kind}})));
        }
        assert!(!readonly_permission(&json!({})));
        for kind in ["read", "search", "execute"] {
            assert!(readonly_permission(&json!({"toolCall": {"kind": kind}})));
        }
    }
}

#[cfg(test)]
mod usage_total_tests {
    use super::*;

    #[test]
    fn reported_total_wins_over_the_sum_for_spend() {
        let reported = cumulative_usage(Some(
            &json!({"inputTokens":7,"outputTokens":3,"totalTokens":42}),
        ))
        .unwrap()
        .unwrap();
        assert_eq!(reported.total_tokens, Some(42));
        assert_eq!(usage_total(&reported), 42);
        let derived = cumulative_usage(Some(&json!({"inputTokens":7,"outputTokens":3})))
            .unwrap()
            .unwrap();
        assert_eq!(derived.total_tokens, None);
        assert_eq!(usage_total(&derived), 10);
    }
}

#[cfg(test)]
mod usage_monotonic_tests {
    use super::*;

    fn usage(input: u64, output: u64, total: Option<u64>) -> Usage {
        Usage {
            input_tokens: Some(input),
            output_tokens: Some(output),
            total_tokens: total,
            ..Usage::default()
        }
    }

    #[test]
    fn decreasing_reported_total_is_a_decrease() {
        let before = usage(5, 5, Some(100));
        assert!(usage_decreased(&before, &usage(6, 6, Some(90))));
        assert!(!usage_decreased(&before, &usage(6, 6, Some(100))));
        assert!(usage_decreased(&before, &usage(6, 6, None)));
        assert!(usage_decreased(&usage(5, 5, None), &usage(6, 6, Some(1))));
        assert!(!usage_decreased(&usage(5, 5, None), &usage(6, 6, Some(12))));
    }
}
