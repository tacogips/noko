//! Long-lived Codex app-server sessions.
use super::{
    approvals::ApprovalDispatcher,
    appserver::CodexIngressFilterTransport,
    home::{self, AuthMode, IsolatedHome},
    homeauth::{HomeAuthHooks, NoopHomeAuthHooks, close_home},
    live::LiveTurn,
    mapper::Mapper,
    translate::{Translation, translate},
};
use crate::{
    core::{
        AgentError, AgentEvent, CodexError, PermissionMode, SessionConfig, TurnInput, TurnResult,
        Vendor,
    },
    driver::proc::{
        BoundedLineFramer, DEFAULT_KILL_GRACE, MAX_STREAM_LINE_BYTES, READ_CHUNK_BYTES, StderrTail,
        spawn_piped_group, terminate_process_group,
    },
    env::resolve_vendor_executable,
    executor::{
        AclProbe, BoxFuture, ClientHandle, EventSink, Executor, FsafeAclProbe, LiveFollowUp,
        LiveTurnIdentity, Session,
    },
};
use noko_acp::{
    conn::{AdmissionFuture, Conn, ConnHandler, Disposition, NotificationFuture},
    wire::{Dialect, RequestId},
};
use noko_clock::Clock;
use serde_json::{Value, json};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use tokio::{io::AsyncReadExt, process::Child, sync::mpsc, task::JoinHandle};
use tokio_util::sync::CancellationToken;

/// Codex app-server executor.
pub struct CodexDriver {
    clock: Arc<dyn Clock>,
    probe: Arc<dyn AclProbe>,
    hooks: Arc<dyn HomeAuthHooks>,
}
impl CodexDriver {
    pub fn new(clock: Arc<dyn Clock>) -> Self {
        Self {
            clock,
            probe: Arc::new(FsafeAclProbe),
            hooks: Arc::new(NoopHomeAuthHooks),
        }
    }
    pub fn with_hooks(
        clock: Arc<dyn Clock>,
        probe: Arc<dyn AclProbe>,
        hooks: Arc<dyn HomeAuthHooks>,
    ) -> Self {
        Self {
            clock,
            probe,
            hooks,
        }
    }
}

enum Notice {
    Event(AgentEvent),
    Complete(Value),
}
struct Handler {
    live: Arc<LiveTurn>,
    mapper: Arc<Mutex<Mapper>>,
    notices: mpsc::UnboundedSender<Notice>,
    approvals: ApprovalDispatcher,
    client: Arc<dyn ClientHandle>,
    mode: PermissionMode,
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
            self.approvals
                .dispatch(
                    id.clone(),
                    method,
                    params,
                    self.mode,
                    self.client.clone(),
                    cancel,
                )
                .map_or(Disposition::Unhandled, Disposition::Run)
        })
    }
    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a> {
        Box::pin(async move {
            if method == "serverRequest/resolved"
                && let Some(id) = params
                    .get("requestId")
                    .and_then(|v| serde_json::from_value::<RequestId>(v.clone()).ok())
            {
                self.approvals.resolved(&id);
            }
            if let Ok(mut mapper) = self.mapper.lock() {
                for event in mapper.observe(method, &params) {
                    let _ = self.notices.send(Notice::Event(event));
                }
            }
            if method == "turn/completed" {
                self.live.complete(&params);
                let _ = self.notices.send(Notice::Complete(params));
            }
        })
    }
}
struct Running {
    child: Child,
    pgid: Option<u32>,
    conn: Conn,
    notices: mpsc::UnboundedReceiver<Notice>,
    mapper: Arc<Mutex<Mapper>>,
    stderr: JoinHandle<()>,
    overflow: Arc<AtomicBool>,
    stderr_failure: CancellationToken,
}
struct CodexSession {
    live: Arc<LiveTurn>,
    config: SessionConfig,
    translation: Translation,
    executable: String,
    clock: Arc<dyn Clock>,
    probe: Arc<dyn AclProbe>,
    hooks: Arc<dyn HomeAuthHooks>,
    client: Arc<dyn ClientHandle>,
    home: Option<IsolatedHome>,
    running: Option<Running>,
    thread: Option<String>,
    turn: Option<String>,
    dead: bool,
    closed: bool,
}
fn transport(message: impl Into<String>) -> AgentError {
    AgentError::Transport {
        code: -32012,
        message: message.into(),
        unknown_outcome: true,
    }
}
async fn call(conn: &Conn, method: &str, params: Value) -> Result<Value, AgentError> {
    conn.call(&CancellationToken::new(), method, params)
        .await
        .map_err(|e| transport(e.message))
}
async fn interrupt_and_settle(
    running: &mut Running,
    thread: Option<&str>,
    turn: &str,
    clock: &dyn Clock,
) -> bool {
    let grace = clock.sleep(DEFAULT_KILL_GRACE);
    tokio::pin!(grace);
    let req_cancel = CancellationToken::new();
    let interrupt = running.conn.call(
        &req_cancel,
        "turn/interrupt",
        json!({"threadId":thread,"turnId":turn}),
    );
    let mut poll = tokio::time::interval(std::time::Duration::from_millis(20));
    let replied = tokio::select! {
        result = interrupt => result.is_ok(),
        _ = &mut grace => false,
        _ = running.stderr_failure.cancelled() => false,
        _ = running.child.wait() => false,
    };
    if !replied {
        return false;
    }
    loop {
        tokio::select! {
            _ = &mut grace => return false,
            _ = running.stderr_failure.cancelled() => return false,
            _ = running.child.wait() => return false,
            _ = poll.tick() => if running.overflow.load(Ordering::Acquire) { return false; },
            notice = running.notices.recv() => match notice {
                Some(Notice::Complete(v)) => {
                    let observed_thread = v.get("threadId").and_then(Value::as_str);
                    let observed_turn = v.pointer("/turn/id").or_else(|| v.get("turnId")).and_then(Value::as_str);
                    if observed_thread == thread && observed_turn == Some(turn) && !running.overflow.load(Ordering::Acquire) { return true; }
                }
                Some(Notice::Event(_)) => {},
                None => return false,
            }
        }
    }
}
impl CodexSession {
    async fn launch(&mut self) -> Result<(), AgentError> {
        let mut extra = self.config.extra_env.clone();
        if let Some(home) = &self.home {
            extra.insert(
                "CODEX_HOME",
                home.private_dir.to_string_lossy().into_owned(),
            );
        }
        let mut args = vec!["app-server".to_owned()];
        args.extend(self.translation.launch_args.clone());
        let (mut child, pgid) = spawn_piped_group(
            &self.executable,
            &args,
            self.config.working_dir.as_deref(),
            &self.config.env,
            &extra,
        )
        .map_err(|e| AgentError::Process(e.to_string()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| transport("missing stdout"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| transport("missing stdin"))?;
        let mut stderr_pipe = child
            .stderr
            .take()
            .ok_or_else(|| transport("missing stderr"))?;
        let (tx, notices) = mpsc::unbounded_channel();
        let mapper = Arc::new(Mutex::new(Mapper::default()));
        let handler = Arc::new(Handler {
            live: self.live.clone(),
            mapper: mapper.clone(),
            notices: tx,
            approvals: ApprovalDispatcher::default(),
            client: self.client.clone(),
            mode: self.config.permissions,
        });
        let overflow = Arc::new(AtomicBool::new(false));
        let stderr_failure = CancellationToken::new();
        let stderr_signal = stderr_failure.clone();
        let conn = Conn::new(
            Arc::new(CodexIngressFilterTransport::from_streams(
                stdout,
                stdin,
                overflow.clone(),
            )),
            Dialect::codex_app_server(),
            handler,
            None,
        );
        let stderr = tokio::spawn(async move {
            let mut framer = BoundedLineFramer::new(MAX_STREAM_LINE_BYTES);
            let mut tail = StderrTail::new();
            let redact = noko_redact::Redactor::new();
            let mut buf = vec![0; READ_CHUNK_BYTES];
            loop {
                let n = match stderr_pipe.read(&mut buf).await {
                    Ok(n) => n,
                    Err(_) => {
                        stderr_signal.cancel();
                        break;
                    }
                };
                if n == 0 {
                    break;
                }
                let Ok(lines) = framer.push_chunk(&buf[..n]) else {
                    stderr_signal.cancel();
                    break;
                };
                for line in lines {
                    tail.push(&line, &redact);
                }
            }
        });
        self.running = Some(Running {
            child,
            pgid,
            conn: conn.clone(),
            notices,
            mapper,
            stderr,
            overflow,
            stderr_failure,
        });
        let startup_clock = self.clock.clone();
        let result = tokio::select! {
            result = async {
            let init = call(
                &conn,
                "initialize",
                json!({"clientInfo":{"name":"noko","version":env!("CARGO_PKG_VERSION")}}),
            )
            .await?;
            if let Some(home) = &self.home
                && init.get("codexHome").and_then(Value::as_str) != home.private_dir.to_str()
            {
                return Err(transport("Codex home mismatch"));
            }
            conn.notify("initialized", json!({}))
                .map_err(|e| transport(e.message))?;
            // A resumed thread takes the same authored restrictions as a new
            // one; otherwise it would run with whatever it was created with.
            let t = &self.translation.thread;
            let (method, mut params) = match &self.thread {
                Some(id) => ("thread/resume", json!({"threadId":id,"excludeTurns":true})),
                None => ("thread/start", json!({"ephemeral":t.ephemeral})),
            };
            let obj = params
                .as_object_mut()
                .ok_or_else(|| transport("invalid thread parameters"))?;
            if let Some(v) = t.model.as_ref().or(self.config.model.as_ref()) {
                obj.insert("model".into(), json!(v));
            }
            if let Some(v) = t
                .cwd
                .as_deref()
                .or_else(|| self.config.working_dir.as_ref().and_then(|p| p.to_str()))
            {
                obj.insert("cwd".into(), json!(v));
            }
            if let Some(v) = &t.sandbox {
                obj.insert("sandbox".into(), json!(v));
            }
            if let Some(v) = &t.approval_policy {
                obj.insert("approvalPolicy".into(), json!(v));
            }
            let reply = call(&conn, method, params).await?;
            let id = reply
                .pointer("/thread/id")
                .or_else(|| reply.get("threadId"))
                .and_then(Value::as_str)
                .ok_or_else(|| transport("missing thread id"))?;
            self.thread = Some(id.to_owned());
            Ok(())
            } => result,
            _ = startup_clock.sleep(std::time::Duration::from_secs(10)) => Err(transport("Codex startup timed out")),
        };
        if result.is_err() {
            self.stop().await;
        }
        result
    }
    async fn stop(&mut self) {
        self.live.clear();
        if let Some(mut running) = self.running.take() {
            tokio::select! { _ = running.conn.close() => {}, _ = self.clock.sleep(DEFAULT_KILL_GRACE) => {} }
            if let Some(pgid) = running.pgid {
                terminate_process_group(pgid, DEFAULT_KILL_GRACE, self.clock.as_ref()).await;
            }
            let _ = running.child.kill().await;
            let _ = running.child.wait().await;
            running.stderr.abort();
            let _ = running.stderr.await;
        }
    }
    async fn prompt_inner(
        &mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &dyn EventSink,
    ) -> Result<TurnResult, AgentError> {
        if self.closed {
            return Err(CodexError::Closed.into());
        }
        if self.dead {
            return Err(CodexError::EphemeralDead.into());
        }
        if self.running.is_none() {
            self.launch().await?;
        }
        let running = self
            .running
            .as_mut()
            .ok_or_else(|| transport("session unavailable"))?;
        if let Ok(mut mapper) = running.mapper.lock() {
            mapper.reset_turn();
        }
        while running.notices.try_recv().is_ok() {}
        let text = self.config.system_prompt.as_ref().map_or_else(
            || input.prompt.clone(),
            |system| format!("{system}\n\n{}", input.prompt),
        );
        let mut contents = vec![json!({"type":"text","text":text})];
        for path in &self.translation.turn.images {
            contents.push(json!({"type":"localImage","path":path}));
        }
        for image in &input.images {
            if let Some(path) = &image.local_path {
                contents.push(json!({"type":"localImage","path":path}));
            } else if let Some(data) = &image.data_base64 {
                contents.push(
                    json!({"type":"image","url":format!("data:{};base64,{}",image.mime_type,data)}),
                );
            }
        }
        let mut params = json!({"threadId":self.thread,"input":contents});
        let obj = params
            .as_object_mut()
            .ok_or_else(|| transport("invalid turn parameters"))?;
        if let Some(model) = input.model_override.as_ref() {
            obj.insert("model".into(), json!(model));
        }
        if let Some(effort) = input
            .effort_override
            .map(|e| e.as_str().to_owned())
            .or_else(|| self.translation.turn.effort.clone())
            .or_else(|| self.config.effort.map(|e| e.as_str().to_owned()))
        {
            obj.insert("effort".into(), json!(effort));
        }
        if let Some(schema) = input.output_schema.as_ref().or(self
            .translation
            .turn
            .output_schema
            .as_ref())
        {
            obj.insert("outputSchema".into(), schema.clone());
        }
        self.live.begin();
        let reply = tokio::select! { biased; _ = cancel.cancelled() => None, _ = running.stderr_failure.cancelled() => Some(Err(transport("Codex stderr failure"))), _ = running.child.wait() => Some(Err(transport("Codex process exited"))), r = call(&running.conn, "turn/start", params) => Some(r) };
        let Some(reply) = reply else {
            self.dead = self.translation.ephemeral;
            self.stop().await;
            return Err(AgentError::Cancelled);
        };
        let reply = match reply {
            Ok(value) => value,
            Err(error) => {
                self.dead = self.translation.ephemeral;
                self.stop().await;
                return Err(error);
            }
        };
        self.turn = reply
            .pointer("/turn/id")
            .or_else(|| reply.get("turnId"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        if let (Some(thread), Some(turn)) = (self.thread.clone(), self.turn.clone())
            && let Some(identity) = LiveTurnIdentity::new(thread, turn)
        {
            self.live
                .activate(identity, running.conn.clone(), cancel.clone());
        }
        let mut result_text = String::new();
        // The last thread total reported during this turn.
        let mut usage = None;
        let mut poll = tokio::time::interval(std::time::Duration::from_millis(20));
        loop {
            tokio::select! { biased;
                _ = cancel.cancelled() => {
                    self.live.clear();
                    let clean = if let Some(id) = self.turn.as_deref() {
                        interrupt_and_settle(running, self.thread.as_deref(), id, self.clock.as_ref()).await
                    } else { false };
                    self.turn = None;
                    if !clean { self.dead = self.translation.ephemeral; self.stop().await; }
                    return Err(AgentError::Cancelled);
                },
                _ = running.stderr_failure.cancelled() => { self.dead = self.translation.ephemeral; self.stop().await; return Err(transport("Codex stderr exceeded limit")); },
                _ = poll.tick() => { if running.overflow.load(Ordering::Acquire) { self.dead = self.translation.ephemeral; self.stop().await; return Err(transport("Codex stdout exceeded limit")); } },
                status = running.child.wait() => { let _ = status; self.dead = self.translation.ephemeral; self.stop().await; return Err(transport("Codex process exited")); },
                notice = running.notices.recv() => match notice { Some(Notice::Event(event)) => { match &event { AgentEvent::TextDelta(t) => result_text.push_str(t), AgentEvent::ResponseSnapshot(t) => result_text = t.clone(), AgentEvent::Usage(u) => usage = Some(u.clone()), _ => {} } sink.emit(event).await?; }, Some(Notice::Complete(v)) => { let observed_thread = v.get("threadId").and_then(Value::as_str); let observed_turn = v.pointer("/turn/id").or_else(|| v.get("turnId")).and_then(Value::as_str); if observed_thread.is_some_and(|id| Some(id) != self.thread.as_deref()) || observed_turn.is_some_and(|id| Some(id) != self.turn.as_deref()) { continue; } self.turn = None; let status = v.pointer("/turn/status").and_then(Value::as_str).unwrap_or("completed"); if status != "completed" && status != "interrupted" { return Err(transport("Codex turn failed")); } return Ok(TurnResult { result_text, vendor_session_id:if self.translation.ephemeral { None } else { self.thread.clone() }, usage, stop_reason:if status == "interrupted" { "cancelled" } else { "end_turn" }.into() }); }, None => { let message = if running.overflow.load(Ordering::Acquire) { "Codex stdout exceeded limit" } else { "Codex connection closed" }; self.turn = None; self.dead = self.translation.ephemeral; self.stop().await; return Err(transport(message)); } }
            }
        }
    }
}
impl Executor for CodexDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            let mut argv = config.arguments.clone();
            if let Some(preset) = config.tool_policy_preset {
                argv.extend(crate::policy::codex_preset_arguments(
                    preset,
                    config.vendor_session_id.is_some() || config.session_reuse,
                    !config.mcp_servers.is_empty(),
                ));
            }
            let servers = crate::routing::validate_mcp_servers(
                crate::routing::AcpMcpMode::V1,
                Vendor::Codex,
                &config.mcp_servers,
            )?;
            if !servers.is_empty()
                && matches!(
                    config.tool_policy_preset,
                    None | Some(crate::core::ToolPolicyPreset::NoTools)
                )
            {
                argv.extend(crate::routing::codex_mcp_override_args(&servers));
            }
            let resolved_provider = crate::routing::resolve_implicit_provider(
                Vendor::Codex,
                config.provider_name.as_deref(),
                config.base_url.as_deref(),
                config.model.as_deref(),
                config.api_key_env.as_deref(),
            )
            .map_err(|e| AgentError::InvalidParams(e.to_string()))?;
            let mut config = config;
            if let Some((provider, chosen_model)) = &resolved_provider {
                argv.extend(crate::routing::codex_configuration_overrides(provider));
                if config.model.is_none() {
                    config.model.clone_from(chosen_model);
                }
            }
            let translation = translate(
                &argv,
                config.vendor_session_id.is_some(),
                config.permissions,
                &config.env,
            )?;
            let executable = resolve_vendor_executable(
                Vendor::Codex,
                config.executable.as_deref(),
                &config.env,
            )?;
            let home = if translation.private_home {
                Some(home::provision(
                    &config.env,
                    if resolved_provider.is_some() {
                        AuthMode::Optional
                    } else {
                        AuthMode::Required
                    },
                    translation.ephemeral,
                    config.codex_auth_coordination.clone(),
                    self.probe.clone(),
                )?)
            } else {
                None
            };
            let mut session = CodexSession {
                live: Arc::new(LiveTurn::default()),
                thread: config.vendor_session_id.clone(),
                config,
                translation,
                executable,
                clock: self.clock.clone(),
                probe: self.probe.clone(),
                hooks: self.hooks.clone(),
                client,
                home,
                running: None,
                turn: None,
                dead: false,
                closed: false,
            };
            if let Err(error) = session.launch().await {
                if let Some(home) = &mut session.home {
                    close_home(
                        home,
                        session.probe.as_ref(),
                        session.hooks.as_ref(),
                        session.clock.as_ref(),
                    )
                    .await?;
                }
                return Err(error);
            }
            Ok(Box::new(session) as Box<dyn Session>)
        })
    }
}
impl Session for CodexSession {
    fn live_follow_up(&self) -> Option<Arc<dyn LiveFollowUp>> {
        Some(self.live.clone())
    }
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            let result = self.prompt_inner(cancel, input, sink).await;
            self.live.clear();
            result
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            if let (Some(r), Some(id)) = (&self.running, &self.turn) {
                call(
                    &r.conn,
                    "turn/interrupt",
                    json!({"threadId":self.thread,"turnId":id}),
                )
                .await?;
            }
            Ok(())
        })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        // An ephemeral thread is not stored by Codex, so it cannot be resumed.
        if self.translation.ephemeral {
            return None;
        }
        self.thread.as_deref()
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            if self.closed {
                return Ok(());
            }
            self.stop().await;
            if let Some(home) = &mut self.home {
                close_home(
                    home,
                    self.probe.as_ref(),
                    self.hooks.as_ref(),
                    self.clock.as_ref(),
                )
                .await?;
            }
            self.closed = true;
            Ok(())
        })
    }
}
