use super::{Agent, PermissionBridge, StreamBridge, V1_META_KEY, V2_META_KEY};
use crate::{
    core::{
        AgentError, ChildEnvironment, Effort, ImageInput, McpServer, PermissionMode, SessionConfig,
        TurnInput,
    },
    executor::{BoxFuture, ClientHandle, Session},
    routing::{AcpMcpMode, validate_mcp_servers},
};
use noko_acp::{
    conn::{Disposition, HandlerError},
    server::turn::{Submission, TurnCoordinator},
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

pub(super) struct SessionEntry {
    pub session: Mutex<Box<dyn Session>>,
    pub cancel: CancellationToken,
    active: Mutex<Option<CancellationToken>>,
    next_turn: std::sync::atomic::AtomicU64,
    permission_turn: Arc<std::sync::atomic::AtomicU64>,
    config: Mutex<crate::core::SessionConfig>,
    admission: Mutex<Admission>,
}
impl SessionEntry {
    pub(super) async fn cancel_all(&self) {
        self.cancel.cancel();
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
}

pub(super) fn internal(message: &str) -> AcpError {
    AcpError::new(ErrorCode::InternalError, message)
}
fn invalid(message: &str) -> AcpError {
    AcpError::new(ErrorCode::InvalidParams, message)
}
fn map_error(error: AgentError) -> AcpError {
    match error {
        AgentError::Cancelled => AcpError::new(ErrorCode::RequestCancelled, "cancelled"),
        AgentError::InvalidParams(message) => invalid(&message),
        AgentError::Protocol { code, message } | AgentError::Transport { code, message, .. } => {
            AcpError {
                code,
                message,
                data: None,
            }
        }
        other => internal(&other.to_string()),
    }
}
fn session_id(params: &Value) -> Result<&str, AcpError> {
    params
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("sessionId required"))
}
fn input(params: &Value) -> TurnInput {
    let prompt = params
        .get("prompt")
        .and_then(Value::as_array)
        .map(|blocks| {
            blocks
                .iter()
                .filter_map(|b| b.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .or_else(|| {
            params
                .get("prompt")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_default();
    TurnInput {
        prompt,
        images: params
            .get("prompt")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter(|item| item.get("type").and_then(Value::as_str) == Some("image"))
                    .map(|item| ImageInput {
                        mime_type: item
                            .get("mimeType")
                            .and_then(Value::as_str)
                            .unwrap_or("application/octet-stream")
                            .into(),
                        data_base64: item.get("data").and_then(Value::as_str).map(str::to_owned),
                        local_path: item.get("path").and_then(Value::as_str).map(PathBuf::from),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        output_schema: params.get("outputSchema").cloned(),
        model_override: None,
        effort_override: None,
    }
}
fn mcp(params: &Value) -> Result<Vec<McpServer>, AcpError> {
    let Some(raw) = params.get("mcpServers") else {
        return Ok(Vec::new());
    };
    let array = raw
        .as_array()
        .ok_or_else(|| invalid("mcpServers must be an array"))?;
    array
        .iter()
        .map(|item| {
            let mut env = ChildEnvironment::new();
            if let Some(entries) = item.get("env") {
                for entry in entries
                    .as_array()
                    .ok_or_else(|| invalid("invalid MCP environment"))?
                {
                    let name = entry
                        .get("name")
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("invalid MCP environment name"))?;
                    let value = entry
                        .get("value")
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("invalid MCP environment value"))?;
                    env.insert(name, value);
                }
            }
            let args = match item.get("args") {
                None => Vec::new(),
                Some(args) => args
                    .as_array()
                    .ok_or_else(|| invalid("invalid MCP arguments"))?
                    .iter()
                    .map(|arg| {
                        arg.as_str()
                            .map(str::to_owned)
                            .ok_or_else(|| invalid("invalid MCP argument"))
                    })
                    .collect::<Result<Vec<_>, _>>()?,
            };
            Ok(McpServer {
                name: item
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or_else(|| invalid("MCP name required"))?
                    .into(),
                server_type: item.get("type").and_then(Value::as_str).map(str::to_owned),
                command: item
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .into(),
                args,
                env,
            })
        })
        .collect()
}

fn config_options(config: &SessionConfig, v2: bool) -> Vec<Value> {
    let Some(effort) = config.effort else {
        return Vec::new();
    };
    let options: Vec<_> = [
        Effort::None,
        Effort::Low,
        Effort::Medium,
        Effort::High,
        Effort::XHigh,
        Effort::Max,
    ]
    .into_iter()
    .map(|value| json!({"value":value.as_str(),"name":value.as_str()}))
    .collect();
    if v2 {
        vec![
            json!({"configId":"effort","name":"Effort","type":"select","currentValue":{"type":"select","value":effort.as_str()},"options":options}),
        ]
    } else {
        vec![
            json!({"id":"effort","name":"Effort","type":"select","currentValue":effort.as_str(),"options":options}),
        ]
    }
}

impl Agent {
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
            "session/new" | "session/resume" => {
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
                    },
                });
                let session = self
                    .executor
                    .open_session(config.clone(), bridge)
                    .await
                    .map_err(map_error)?;
                let options = config_options(&config, v2);
                self.sessions.lock().await.insert(
                    id.clone(),
                    Arc::new(SessionEntry {
                        session: Mutex::new(session),
                        cancel: CancellationToken::new(),
                        active: Mutex::new(None),
                        next_turn: std::sync::atomic::AtomicU64::new(1),
                        permission_turn,
                        config: Mutex::new(config),
                        admission: Mutex::new(Admission::default()),
                    }),
                );
                Ok(json!({"sessionId":id,"configOptions":options}))
            }
            "session/list" => {
                let sessions: Vec<_> = self
                    .sessions
                    .lock()
                    .await
                    .keys()
                    .map(|id| json!({"sessionId":id}))
                    .collect();
                Ok(json!({"sessions":sessions}))
            }
            "session/close" | "session/delete" => {
                let entry = self
                    .sessions
                    .lock()
                    .await
                    .remove(session_id(&params)?)
                    .ok_or_else(|| {
                        AcpError::new(ErrorCode::ResourceNotFound, "session not found")
                    })?;
                entry.cancel_all().await;
                entry
                    .session
                    .lock()
                    .await
                    .close()
                    .await
                    .map_err(map_error)?;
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
                let usage = result.usage.as_ref().map(|usage| json!({"inputTokens":usage.input_tokens,"outputTokens":usage.output_tokens,"cachedInputTokens":usage.cached_input_tokens,"contextUsed":usage.context_used,"contextWindow":usage.context_window,"costUsd":usage.cost_usd}));
                Ok(
                    json!({"stopReason":result.stop_reason,"_meta":{(V1_META_KEY):{"vendor":config.vendor.as_str(),"model":config.model,"resultText":result.result_text,"vendorSessionId":result.vendor_session_id,"usage":usage}}}),
                )
            }
            "session/set_model" if !v2 => {
                let entry = self.entry(session_id(&params)?).await?;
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
            if let Some(cancel) = entry.active.lock().await.as_ref() {
                cancel.cancel();
            }
            let mut admission = entry.admission.lock().await;
            for id in admission.coordinator.handle_session_cancel() {
                if let Some(record) = admission.turns.get(&id) {
                    record.state.send_replace(2);
                }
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
        let state = self
            .connection()
            .await
            .map_err(|e| AgentError::Internal(e.message))?;
        let bridge = StreamBridge::new(state.conn.clone(), id.clone(), turn).with_version(v2);
        let turn_cancel = entry.cancel.child_token();
        let mut session = entry.session.lock().await;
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
            let _ = state.conn.notify(
                "session/update",
                json!({"sessionId":id,"update":{"sessionUpdate":"state_update","state":"running"}}),
            );
        }
        let mut input = input;
        let config = entry.config.lock().await;
        input.model_override = config.model.clone();
        input.effort_override = config.effort;
        drop(config);
        let prompt = session.prompt(turn_cancel.clone(), input, &bridge);
        tokio::pin!(prompt);
        let result = tokio::select! {
            () = cancel.cancelled() => { turn_cancel.cancel(); prompt.await },
            result = &mut prompt => result,
        };
        bridge.settle(result.is_ok()).await?;
        *entry.active.lock().await = None;
        if v2 {
            let config = entry.config.lock().await;
            let meta = result.as_ref().ok().map(|result| json!({"vendor":config.vendor.as_str(),"model":config.model,"resultText":result.result_text,"vendorSessionId":result.vendor_session_id,"usage":result.usage.as_ref().map(|u|json!({"inputTokens":u.input_tokens,"outputTokens":u.output_tokens,"contextUsed":u.context_used,"contextWindow":u.context_window}))}));
            let _ = state.conn.notify("session/update",json!({"sessionId":id,"update":{"sessionUpdate":"state_update","state":"idle","stopReason":result.as_ref().map_or("cancelled", |r|r.stop_reason.as_str()),"_meta":{(V2_META_KEY):meta}}}));
        }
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
        if cancel.is_cancelled() {
            return Disposition::Reject(AcpError::new(ErrorCode::RequestCancelled, "cancelled"));
        }
        let key = params.get("idempotencyKey").and_then(Value::as_str);
        let (turn, mut state_rx) = {
            let mut admission = entry.admission.lock().await;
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
                TurnRecord {
                    state,
                    started: false,
                }
            });
            (turn, record.state.subscribe())
        };
        let agent = self.clone();
        let turn_input = input(&params);
        Disposition::Run(Box::pin(async move {
            loop {
                let status = *state_rx.borrow_and_update();
                if status == 1 {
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
                let running_entry = entry.clone();
                tokio::spawn(async move {
                    let _ = agent
                        .run_turn(
                            running_entry.clone(),
                            id,
                            turn,
                            CancellationToken::new(),
                            turn_input,
                            true,
                        )
                        .await;
                    let mut admission = running_entry.admission.lock().await;
                    if let Some(next) = admission.coordinator.dequeue_at_idle()
                        && let Some(record) = admission.turns.get(&next)
                    {
                        record.state.send_replace(1);
                    }
                });
            }
            Ok(json!({"messageId":format!("m{turn}")}))
        }))
    }
}
