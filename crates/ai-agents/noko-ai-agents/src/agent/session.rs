use super::session_helpers::{
    config_options, input, invalid, map_error, map_error_ref, mcp, normalized_path, session_id,
};
use super::{Agent, PermissionBridge, StreamBridge, V1_META_KEY, V2_META_KEY};
use crate::{
    core::{AgentError, Effort, PermissionMode, TurnInput, Usage},
    executor::{BoxFuture, ClientHandle, Session},
    routing::{AcpMcpMode, validate_mcp_servers},
};
use noko_acp::{
    conn::{Disposition, HandlerError},
    server::turn::{Submission, TurnCoordinator},
    types::shared::{decode_list_cursor, encode_list_cursor},
    wire::{AcpError, ErrorCode},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, atomic::Ordering},
};
use tokio::sync::{Mutex, watch};
use tokio_util::sync::CancellationToken;

/// Wire form of a turn's usage. `totalTokens` is the vendor's total or null.
fn usage_meta(usage: &Usage) -> Value {
    json!({"inputTokens":usage.input_tokens,"outputTokens":usage.output_tokens,"cachedInputTokens":usage.cached_input_tokens,"reasoningOutputTokens":usage.reasoning_output_tokens,"totalTokens":usage.total_tokens,"contextUsed":usage.context_used,"contextWindow":usage.context_window,"costUsd":usage.cost_usd})
}

pub(super) struct SessionEntry {
    pub session: Mutex<Box<dyn Session>>,
    cancel: Mutex<CancellationToken>,
    pub(super) closed: std::sync::atomic::AtomicBool,
    history: Arc<std::sync::Mutex<Vec<Value>>>,
    updated_at: Mutex<noko_clock::InstantUtc>,
    pub(super) lifecycle: Mutex<Option<tokio::task::JoinHandle<Result<(), AgentError>>>>,
    active: Mutex<Option<CancellationToken>>,
    next_turn: std::sync::atomic::AtomicU64,
    next_message: std::sync::atomic::AtomicU64,
    permission_turn: Arc<std::sync::atomic::AtomicU64>,
    config: Mutex<crate::core::SessionConfig>,
    admission: Mutex<Admission>,
}
impl SessionEntry {
    pub(super) async fn cancel_all(&self) {
        self.cancel.lock().await.cancel();
        let mut admission = self.admission.lock().await;
        for id in admission.coordinator.handle_session_cancel() {
            if let Some(record) = admission.turns.get(&id) {
                record.state.send_replace(2);
            }
        }
    }
}
struct SessionPermissionBridge {
    bridge: PermissionBridge,
    turn: Arc<std::sync::atomic::AtomicU64>,
}
impl ClientHandle for SessionPermissionBridge {
    fn allows_tool_kind(&self, kind: &str) -> bool {
        self.bridge.allows_tool_kind(kind)
    }

    fn request_question(
        &self,
        cancel: CancellationToken,
        prompt: String,
        options: Vec<String>,
    ) -> BoxFuture<'_, Option<String>> {
        self.bridge.request_question(cancel, prompt, options)
    }

    fn request_permission(
        &self,
        cancel: CancellationToken,
        mut prompt: crate::core::PermissionPrompt,
    ) -> BoxFuture<'_, crate::core::PermissionDecision> {
        let turn = self.turn.load(Ordering::Acquire);
        prompt.tool_call_id = format!("t{turn}-{}", prompt.tool_call_id);
        self.bridge.request_permission(cancel, prompt)
    }
}

#[derive(Default)]
struct Admission {
    coordinator: TurnCoordinator,
    turns: HashMap<u64, TurnRecord>,
}
struct TurnRecord {
    state: watch::Sender<u8>,
    started: bool,
    message_id: String,
    stream_turn: u64,
}

pub(super) fn internal(message: &str) -> AcpError {
    AcpError::new(ErrorCode::InternalError, message)
}

impl Agent {
    pub(crate) async fn live_follow_up(
        &self,
        id: &str,
    ) -> Option<Arc<dyn crate::executor::LiveFollowUp>> {
        let entry = self.entry(id).await.ok()?;
        if entry.closed.load(Ordering::Acquire) {
            return None;
        }
        let session = entry.session.lock().await;
        if entry.closed.load(Ordering::Acquire) {
            return None;
        }
        session.live_follow_up()
    }

    async fn entry(&self, id: &str) -> Result<Arc<SessionEntry>, AcpError> {
        self.sessions
            .lock()
            .await
            .get(id)
            .cloned()
            .ok_or_else(|| AcpError::new(ErrorCode::ResourceNotFound, "session not found"))
    }
    pub(super) async fn request_impl(
        &self,
        v2: bool,
        cancel: CancellationToken,
        method: &str,
        params: Value,
    ) -> Result<Value, AcpError> {
        match method {
            "session/resume" => {
                let id = session_id(&params)?.to_owned();
                if v2
                    && let Some(replay) = params.get("replayFrom")
                    && replay.get("type").and_then(Value::as_str) != Some("start")
                {
                    return Err(invalid("unsupported replayFrom"));
                }
                let entry = self.entry(&id).await?;
                let mut lifecycle = entry.lifecycle.lock().await;
                if !self
                    .sessions
                    .lock()
                    .await
                    .get(&id)
                    .is_some_and(|current| Arc::ptr_eq(current, &entry))
                {
                    return Err(AcpError::new(
                        ErrorCode::ResourceNotFound,
                        "session not found",
                    ));
                }
                if let Some(closing) = lifecycle.take() {
                    closing
                        .await
                        .map_err(|error| internal(&error.to_string()))?
                        .map_err(map_error)?;
                }
                if entry.closed.load(Ordering::Acquire) {
                    let config = entry.config.lock().await.clone();
                    let state = self.connection().await?;
                    let bridge = Arc::new(SessionPermissionBridge {
                        turn: entry.permission_turn.clone(),
                        bridge: PermissionBridge {
                            state,
                            session_id: id.clone(),
                            mode: config.permissions,
                            v2,
                            clock: self.clock.clone(),
                            cancel_grace: self.config.permission_cancel_grace,
                            allowed_tool_kinds: self.config.allowed_tool_kinds.clone(),
                        },
                    });
                    let mut session = entry.session.lock().await;
                    if entry.closed.load(Ordering::Acquire) {
                        *session = self
                            .executor
                            .open_session(config, bridge)
                            .await
                            .map_err(map_error)?;
                        *entry.cancel.lock().await = CancellationToken::new();
                        *entry.admission.lock().await = Admission::default();
                        entry.closed.store(false, Ordering::Release);
                    }
                }
                let config = entry.config.lock().await;
                let options = config_options(&config, v2);
                if v2 {
                    let conn = self.connection().await?.conn;
                    let running = entry.active.lock().await.is_some();
                    let history = entry
                        .history
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if params.get("replayFrom").is_some() {
                        for update in history.iter() {
                            conn.notify("session/update", json!({"sessionId":id,"update":update}))
                                .map_err(|e| internal(&e.message))?;
                        }
                        conn.notify(
                            "session/update",
                            json!({"sessionId":id,"update":{"sessionUpdate":"replay_complete"}}),
                        )
                        .map_err(|e| internal(&e.message))?;
                    }
                    let state = if running { "running" } else { "idle" };
                    conn.notify("session/update",json!({"sessionId":id,"update":{"sessionUpdate":"state_update","state":state}})).map_err(|e| internal(&e.message))?;
                    conn.notify("session/update",json!({"sessionId":id,"update":{"sessionUpdate":"session_info_update","configOptions":options}})).map_err(|e| internal(&e.message))?;
                }
                Ok(json!({"sessionId":id,"configOptions":options}))
            }
            "session/new" => {
                if method == "session/new" {
                    let cwd = params
                        .get("cwd")
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("absolute cwd required"))?;
                    if !std::path::Path::new(cwd).is_absolute() {
                        return Err(invalid("absolute cwd required"));
                    }
                }
                let state = self.connection().await?;
                let id = format!("s{}", self.next_session.fetch_add(1, Ordering::Relaxed));
                let mut config = self.config.default_config.clone();
                config.vendor = self.config.default_vendor;
                config.working_dir = params.get("cwd").and_then(Value::as_str).map(PathBuf::from);
                let meta = params.get("_meta");
                let key = if v2 { V2_META_KEY } else { V1_META_KEY };
                config.vendor_session_id = meta
                    .and_then(|m| m.get(key))
                    .and_then(|m| m.get("vendorSessionId"))
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                if let Some(mode) = meta
                    .and_then(|m| m.get("permissionMode"))
                    .and_then(Value::as_str)
                {
                    config.permissions = if mode == "none" {
                        PermissionMode::None
                    } else {
                        PermissionMode::Ask
                    };
                }
                let servers = if !v2 && !config.vendor.supports_mcp() {
                    Vec::new()
                } else {
                    mcp(&params)?
                };
                config.mcp_servers = validate_mcp_servers(
                    if v2 { AcpMcpMode::V2 } else { AcpMcpMode::V1 },
                    config.vendor,
                    &servers,
                )
                .map_err(map_error)?;
                let permission_turn = Arc::new(std::sync::atomic::AtomicU64::new(0));
                let bridge = Arc::new(SessionPermissionBridge {
                    turn: permission_turn.clone(),
                    bridge: PermissionBridge {
                        state,
                        session_id: id.clone(),
                        mode: config.permissions,
                        v2,
                        clock: self.clock.clone(),
                        cancel_grace: self.config.permission_cancel_grace,
                        allowed_tool_kinds: self.config.allowed_tool_kinds.clone(),
                    },
                });
                let session = self
                    .executor
                    .open_session(config.clone(), bridge)
                    .await
                    .map_err(map_error)?;
                if let Some(id) = session.vendor_session_id().filter(|id| !id.is_empty()) {
                    config.vendor_session_id = Some(id.to_owned());
                }
                let options = config_options(&config, v2);
                self.sessions.lock().await.insert(
                    id.clone(),
                    Arc::new(SessionEntry {
                        session: Mutex::new(session),
                        cancel: Mutex::new(CancellationToken::new()),
                        closed: std::sync::atomic::AtomicBool::new(false),
                        history: Arc::new(std::sync::Mutex::new(Vec::new())),
                        updated_at: Mutex::new(self.clock.now()),
                        lifecycle: Mutex::new(None),
                        active: Mutex::new(None),
                        next_turn: std::sync::atomic::AtomicU64::new(1),
                        next_message: std::sync::atomic::AtomicU64::new(0),
                        permission_turn,
                        config: Mutex::new(config),
                        admission: Mutex::new(Admission::default()),
                    }),
                );
                Ok(json!({"sessionId":id,"configOptions":options}))
            }
            "session/list" => {
                let entries: Vec<_> = self
                    .sessions
                    .lock()
                    .await
                    .iter()
                    .map(|(id, entry)| (id.clone(), entry.clone()))
                    .collect();
                let cwd = params
                    .get("cwd")
                    .and_then(Value::as_str)
                    .map(|path| normalized_path(std::path::Path::new(path)));
                let mut sessions = Vec::new();
                for (id, entry) in entries {
                    let config = entry.config.lock().await;
                    if cwd.as_ref().is_none_or(|cwd| {
                        config
                            .working_dir
                            .as_ref()
                            .is_some_and(|path| normalized_path(path) == *cwd)
                    }) {
                        sessions.push((id, *entry.updated_at.lock().await));
                    }
                }
                sessions.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                let offset = match params.get("cursor") {
                    None | Some(Value::Null) => 0,
                    Some(Value::String(cursor)) => decode_list_cursor(cursor)?,
                    Some(_) => return Err(invalid("invalid session cursor")),
                };
                if offset > sessions.len() {
                    return Err(invalid("invalid session cursor"));
                }
                let end = offset.saturating_add(50).min(sessions.len());
                let page: Vec<_> = sessions[offset..end]
                    .iter()
                    .map(|(id, updated)| json!({"sessionId":id,"updatedAt":updated.to_rfc3339()}))
                    .collect();
                let mut response = json!({"sessions":page});
                if end < sessions.len() {
                    response["nextCursor"] = json!(encode_list_cursor(end)?);
                }
                Ok(response)
            }
            "session/close" | "session/delete" => {
                let id = session_id(&params)?;
                let entry = if method == "session/delete" {
                    self.sessions.lock().await.remove(id)
                } else {
                    self.sessions.lock().await.get(id).cloned()
                };
                let Some(entry) = entry else {
                    return Ok(json!({}));
                };
                let mut lifecycle = entry.lifecycle.lock().await;
                if entry.closed.swap(true, Ordering::AcqRel) {
                    return Ok(json!({}));
                }
                entry.cancel_all().await;
                if v2 {
                    let mut running = {
                        let admission = entry.admission.lock().await;
                        admission
                            .turns
                            .values()
                            .filter(|record| *record.state.borrow() == 1)
                            .map(|record| record.state.subscribe())
                            .collect::<Vec<_>>()
                    };
                    for state in &mut running {
                        while *state.borrow_and_update() == 1 {
                            if state.changed().await.is_err() {
                                break;
                            }
                        }
                    }
                    entry
                        .session
                        .lock()
                        .await
                        .close()
                        .await
                        .map_err(map_error)?;
                } else {
                    let closing_entry = entry.clone();
                    *lifecycle = Some(tokio::spawn(async move {
                        closing_entry.session.lock().await.close().await
                    }));
                }
                Ok(json!({}))
            }
            "session/prompt" => {
                let id = session_id(&params)?.to_owned();
                let entry = self.entry(&id).await?;
                let turn = entry.next_turn.fetch_add(1, Ordering::Relaxed);
                let result = self
                    .run_turn(entry.clone(), id, turn, cancel, input(&params), false)
                    .await
                    .map_err(map_error)?;
                let config = entry.config.lock().await;
                let usage = result.usage.as_ref().map(usage_meta);
                Ok(
                    json!({"stopReason":result.stop_reason,"_meta":{(V1_META_KEY):{"vendor":config.vendor.as_str(),"model":config.model,"resultText":result.result_text,"vendorSessionId":result.vendor_session_id,"usage":usage}}}),
                )
            }
            "session/set_model" if !v2 => {
                let entry = self.entry(session_id(&params)?).await?;
                let _lifecycle = entry.lifecycle.lock().await;
                if entry.closed.load(Ordering::Acquire) {
                    return Err(AcpError::new(
                        ErrorCode::ResourceNotFound,
                        "session not found",
                    ));
                }
                let model = params
                    .get("modelId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| invalid("modelId required"))?;
                entry.config.lock().await.model = Some(model.to_owned());
                Ok(json!({}))
            }
            "session/set_config_option" => {
                let id = session_id(&params)?.to_owned();
                let entry = self.entry(&id).await?;
                let _lifecycle = entry.lifecycle.lock().await;
                if entry.closed.load(Ordering::Acquire) {
                    return Err(AcpError::new(
                        ErrorCode::ResourceNotFound,
                        "session not found",
                    ));
                }
                let option = params
                    .get("configId")
                    .or_else(|| params.get("id"))
                    .and_then(Value::as_str)
                    .ok_or_else(|| invalid("configId required"))?;
                let value = params
                    .get("value")
                    .and_then(|v| {
                        if v2 {
                            if v.get("type").and_then(Value::as_str) == Some("select") {
                                v.get("value").and_then(Value::as_str)
                            } else {
                                None
                            }
                        } else {
                            v.as_str()
                        }
                    })
                    .ok_or_else(|| invalid("invalid configuration value"))?;
                let mut config = entry.config.lock().await;
                if option != "effort" || config.effort.is_none() {
                    return Err(invalid("unsupported configuration option"));
                }
                let effort: Effort = value
                    .parse()
                    .map_err(|_| invalid("unsupported configuration value"))?;
                let changed = config.effort != Some(effort);
                config.effort = Some(effort);
                let options = config_options(&config, v2);
                drop(config);
                if v2 && changed {
                    self.connection().await?.conn.notify("session/update", json!({"sessionId":id,"update":{"sessionUpdate":"config_option_update","configOptions":options}})).map_err(|e| internal(&e.message))?;
                }
                Ok(json!({"configOptions":options}))
            }
            _ => Err(AcpError::new(ErrorCode::MethodNotFound, "method not found")),
        }
    }
    pub(super) async fn notify_impl(&self, method: &str, params: Value) {
        if method == "session/cancel"
            && let Ok(id) = session_id(&params)
            && let Ok(entry) = self.entry(id).await
        {
            {
                let mut admission = entry.admission.lock().await;
                for id in admission.coordinator.handle_session_cancel() {
                    if let Some(record) = admission.turns.get(&id) {
                        record.state.send_replace(2);
                    }
                }
            }
            if let Some(cancel) = entry.active.lock().await.as_ref() {
                cancel.cancel();
            }
        }
    }
    async fn run_turn(
        &self,
        entry: Arc<SessionEntry>,
        id: String,
        turn: u64,
        cancel: CancellationToken,
        input: TurnInput,
        v2: bool,
    ) -> Result<crate::core::TurnResult, AgentError> {
        if !v2 && entry.closed.load(Ordering::Acquire) {
            return Err(AgentError::InvalidParams("session closed".into()));
        }
        let state = self
            .connection()
            .await
            .map_err(|e| AgentError::Internal(e.message))?;
        let bridge = StreamBridge::new(state.conn.clone(), id.clone(), turn)
            .with_version(v2)
            .with_history(entry.history.clone())
            .with_message_id(format!(
                "a{}",
                entry.next_turn.fetch_add(1, Ordering::Relaxed)
            ));
        *entry.updated_at.lock().await = self.clock.now();
        let turn_cancel = entry.cancel.lock().await.child_token();
        let mut session = if v2 {
            entry.session.lock().await
        } else {
            entry.session.try_lock().map_err(|_| AgentError::Protocol {
                code: -32600,
                message: "session already has an active prompt".into(),
            })?
        };
        entry.permission_turn.store(turn, Ordering::Release);
        *entry.active.lock().await = Some(turn_cancel.clone());
        if v2
            && entry
                .admission
                .lock()
                .await
                .coordinator
                .interrupt_requested()
        {
            turn_cancel.cancel();
        }
        if v2 {
            let _ = bridge.notify(json!({"sessionUpdate":"state_update","state":"running"}));
        }
        let mut input = input;
        let config = entry.config.lock().await;
        input.model_override = config.model.clone();
        input.effort_override = config.effort;
        drop(config);
        let result = {
            let prompt = session.prompt(turn_cancel.clone(), input, &bridge);
            tokio::pin!(prompt);
            tokio::select! {
                () = cancel.cancelled() => { turn_cancel.cancel(); prompt.await },
                result = &mut prompt => result,
            }
        };
        if let Ok(result) = &result
            && result.stop_reason != "cancelled"
            && !turn_cancel.is_cancelled()
            && let Some(id) = result
                .vendor_session_id
                .as_deref()
                .filter(|id| !id.is_empty())
                .or_else(|| session.vendor_session_id().filter(|id| !id.is_empty()))
        {
            entry.config.lock().await.vendor_session_id = Some(id.to_owned());
        }
        if !v2 {
            if let Err(error) = bridge
                .settle(
                    matches!(&result, Ok(result) if result.stop_reason == "end_turn")
                        && !turn_cancel.is_cancelled(),
                )
                .await
            {
                *entry.active.lock().await = None;
                return Err(error);
            }
        } else {
            let cancelled = turn_cancel.is_cancelled()
                || matches!(&result, Err(AgentError::Cancelled))
                || matches!(&result, Ok(result) if result.stop_reason == "cancelled");
            if let Err(error) = bridge
                .settle(
                    !cancelled && matches!(&result, Ok(result) if result.stop_reason == "end_turn"),
                )
                .await
            {
                *entry.active.lock().await = None;
                return Err(error);
            }
            let config = entry.config.lock().await;
            let update = if cancelled {
                json!({"sessionUpdate":"state_update","state":"idle","stopReason":"cancelled"})
            } else if let Ok(result) = &result {
                let meta = json!({"vendor":config.vendor.as_str(),"model":config.model,"resultText":result.result_text,"vendorSessionId":result.vendor_session_id,"usage":result.usage.as_ref().map(usage_meta)});
                json!({"sessionUpdate":"state_update","state":"idle","stopReason":result.stop_reason,"_meta":{(V2_META_KEY):meta}})
            } else if let Err(error) = &result {
                json!({"sessionUpdate":"state_update","state":"idle","stopReason":"error","error":map_error_ref(error)})
            } else {
                unreachable!()
            };
            let _ = bridge.notify(update);
        }
        *entry.active.lock().await = None;
        result
    }
    pub(super) async fn admit_impl(&self, cancel: CancellationToken, params: Value) -> Disposition {
        let id = match session_id(&params) {
            Ok(id) => id.to_owned(),
            Err(e) => return Disposition::Reject(e),
        };
        let entry = match self.entry(&id).await {
            Ok(entry) => entry,
            Err(e) => return Disposition::Reject(e),
        };
        if entry.closed.load(Ordering::Acquire) {
            return Disposition::Reject(invalid("session closed"));
        }
        if cancel.is_cancelled() {
            return Disposition::Reject(AcpError::new(ErrorCode::RequestCancelled, "cancelled"));
        }
        let key = params.get("idempotencyKey").and_then(Value::as_str);
        let (turn, stream_turn, message_id, mut state_rx) = {
            let mut admission = entry.admission.lock().await;
            if entry.closed.load(Ordering::Acquire) {
                return Disposition::Reject(invalid("session closed"));
            }
            let submission = match admission.coordinator.submit_prompt(key) {
                Ok(s) => s,
                Err(e) => return Disposition::Reject(e),
            };
            let (turn, ready) = match submission {
                Submission::Inserted(id) => (id, true),
                Submission::Held(id) => (id, false),
            };
            let record = admission.turns.entry(turn).or_insert_with(|| {
                let (state, _) = watch::channel(u8::from(ready));
                let stream_turn = entry.next_message.fetch_add(1, Ordering::Relaxed);
                TurnRecord {
                    state,
                    started: false,
                    message_id: format!("m{stream_turn}"),
                    stream_turn,
                }
            });
            (
                turn,
                record.stream_turn,
                record.message_id.clone(),
                record.state.subscribe(),
            )
        };
        let agent = self.clone();
        let turn_input = input(&params);
        let prompt_content = params.get("prompt").cloned().unwrap_or_else(|| json!([]));
        Disposition::Run(Box::pin(async move {
            loop {
                let status = *state_rx.borrow_and_update();
                if status == 1 || status == 3 {
                    break;
                }
                if status == 2 {
                    return Err(HandlerError::Protocol(AcpError::new(
                        ErrorCode::RequestCancelled,
                        "cancelled",
                    )));
                }
                tokio::select! {
                    biased;
                    () = cancel.cancelled() => {
                        let mut admission = entry.admission.lock().await;
                        if admission.coordinator.cancel_before_insert(turn) {
                            if let Some(record) = admission.turns.get(&turn) { record.state.send_replace(2); }
                            return Err(HandlerError::Protocol(AcpError::new(ErrorCode::RequestCancelled,"cancelled")));
                        }
                    }
                    changed = state_rx.changed() => if changed.is_err() { return Err(HandlerError::Internal("admission closed".into())); }
                }
            }
            let should_start = {
                let mut admission = entry.admission.lock().await;
                let record = admission
                    .turns
                    .get_mut(&turn)
                    .ok_or_else(|| HandlerError::Internal("turn missing".into()))?;
                if record.started {
                    false
                } else {
                    record.started = true;
                    true
                }
            };
            if should_start {
                let content = if prompt_content.is_array() {
                    prompt_content
                } else {
                    json!([{"type":"text","text":prompt_content}])
                };
                let insertion = match agent.connection().await {
                    Ok(state) => StreamBridge::new(state.conn, id.clone(), turn)
                        .with_version(true)
                        .with_history(entry.history.clone())
                        .notify(json!({"sessionUpdate":"user_message","messageId":message_id,"content":content})),
                    Err(error) => Err(AgentError::Internal(error.message)),
                };
                if insertion.is_err() {
                    let mut admission = entry.admission.lock().await;
                    if let Some(record) = admission.turns.get(&turn) {
                        record.state.send_replace(3);
                    }
                    if let Some(next) = admission.coordinator.dequeue_at_idle()
                        && let Some(record) = admission.turns.get(&next)
                    {
                        record.state.send_replace(1);
                    }
                    return Ok(json!({"messageId":message_id}));
                }
                let running_entry = entry.clone();
                tokio::spawn(async move {
                    let _ = agent
                        .run_turn(
                            running_entry.clone(),
                            id,
                            stream_turn,
                            CancellationToken::new(),
                            turn_input,
                            true,
                        )
                        .await;
                    let mut admission = running_entry.admission.lock().await;
                    if let Some(record) = admission.turns.get(&turn) {
                        record.state.send_replace(3);
                    }
                    if let Some(next) = admission.coordinator.dequeue_at_idle()
                        && let Some(record) = admission.turns.get(&next)
                    {
                        record.state.send_replace(1);
                    }
                });
            }
            Ok(json!({"messageId":message_id}))
        }))
    }
}

#[cfg(test)]
mod usage_meta_tests {
    use super::*;

    #[test]
    fn wire_usage_carries_only_the_reported_total() {
        let mut usage = Usage {
            input_tokens: Some(7),
            output_tokens: Some(3),
            total_tokens: Some(42),
            ..Usage::default()
        };
        assert_eq!(usage_meta(&usage)["totalTokens"], 42);
        usage.total_tokens = None;
        assert!(usage_meta(&usage)["totalTokens"].is_null());
    }
}
