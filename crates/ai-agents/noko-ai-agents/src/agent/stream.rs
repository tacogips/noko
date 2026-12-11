use crate::{
    core::{AgentError, AgentEvent, Usage},
    executor::{BoxFuture, EventSink},
};
use noko_acp::conn::Conn;
use serde_json::{Value, json};
use std::{collections::HashMap, sync::Arc};
use tokio::sync::Mutex;

#[derive(Default)]
struct StreamState {
    text: String,
    tools: HashMap<String, (u8, String)>,
}

/// Translates turn events to ordered ACP notifications.
pub struct StreamBridge {
    conn: Conn,
    session_id: String,
    turn: u64,
    message_id: String,
    v2: bool,
    state: Mutex<StreamState>,
    history: Option<Arc<std::sync::Mutex<Vec<Value>>>>,
}
impl StreamBridge {
    pub fn new(conn: Conn, session_id: String, turn: u64) -> Self {
        Self {
            conn,
            session_id,
            turn,
            message_id: format!("a{turn}"),
            v2: false,
            state: Mutex::new(StreamState::default()),
            history: None,
        }
    }
    pub fn with_version(mut self, v2: bool) -> Self {
        self.v2 = v2;
        self
    }
    pub(super) fn with_history(mut self, history: Arc<std::sync::Mutex<Vec<Value>>>) -> Self {
        self.history = Some(history);
        self
    }
    pub(super) fn with_message_id(mut self, message_id: String) -> Self {
        self.message_id = message_id;
        self
    }
    fn message_id(&self, thought: bool) -> String {
        if thought {
            format!("{}-thought", self.message_id)
        } else {
            self.message_id.clone()
        }
    }
    pub(super) fn notify(&self, update: Value) -> Result<(), AgentError> {
        let mut history = self.history.as_ref().map(|history| {
            history
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
        });
        self.conn
            .notify(
                "session/update",
                json!({"sessionId":self.session_id,"update":update}),
            )
            .map_err(|e| AgentError::Internal(e.message))?;
        if let Some(history) = &mut history {
            match update.get("sessionUpdate").and_then(Value::as_str) {
                Some("user_message") => history.push(update),
                Some(kind @ ("agent_message_chunk" | "agent_thought_chunk")) => {
                    let whole = if kind == "agent_message_chunk" {
                        "agent_message"
                    } else {
                        "agent_thought"
                    };
                    let message_id = update
                        .get("messageId")
                        .cloned()
                        .unwrap_or_else(|| json!(self.message_id(kind == "agent_thought_chunk")));
                    let text = update
                        .pointer("/content/text")
                        .and_then(Value::as_str)
                        .unwrap_or_default();
                    if let Some(existing) = history.iter_mut().find(|item| {
                        item["sessionUpdate"] == whole && item["messageId"] == message_id
                    }) {
                        if let Some(content) = existing.pointer_mut("/content/0/text")
                            && let Some(current) = content.as_str()
                        {
                            *content = json!(format!("{current}{text}"));
                        }
                    } else {
                        history.push(json!({"sessionUpdate":whole,"messageId":message_id,"content":[{"type":"text","text":text}]}));
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }
    pub async fn settle(&self, success: bool) -> Result<(), AgentError> {
        let mut state = self.state.lock().await;
        for (id, (rank, status)) in &mut state.tools {
            if *rank < 2 {
                self.notify(json!({"sessionUpdate":"tool_call_update","toolCallId":id,"status":if success { "completed" } else { "failed" }}))?;
                *rank = 2;
                *status = if success { "completed" } else { "failed" }.into();
            }
        }
        Ok(())
    }
}
/// Build a `usage_update` carrying only the values the vendor reported.
fn usage_update(usage: &Usage) -> Option<Value> {
    let fields = [
        ("used", usage.context_used.map(Value::from)),
        ("size", usage.context_window.map(Value::from)),
        ("inputTokens", usage.input_tokens.map(Value::from)),
        ("outputTokens", usage.output_tokens.map(Value::from)),
        (
            "cachedInputTokens",
            usage.cached_input_tokens.map(Value::from),
        ),
        (
            "reasoningOutputTokens",
            usage.reasoning_output_tokens.map(Value::from),
        ),
        (
            "costUsd",
            usage
                .cost_usd
                .filter(|cost| cost.is_finite())
                .map(Value::from),
        ),
    ];
    let mut update: serde_json::Map<String, Value> = fields
        .into_iter()
        .filter_map(|(name, value)| Some((name.to_owned(), value?)))
        .collect();
    if update.is_empty() {
        return None;
    }
    update.insert("sessionUpdate".into(), "usage_update".into());
    Some(Value::Object(update))
}
impl EventSink for StreamBridge {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            let mut state = self.state.lock().await;
            let update = match event {
                AgentEvent::PermissionDenied {
                    tool_name,
                    request_id,
                } => Some(
                    json!({"sessionUpdate":"permission_denied","toolName":tool_name,"requestId":request_id}),
                ),
                AgentEvent::TextDelta(text) => {
                    state.text.push_str(&text);
                    Some(
                        json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}),
                    )
                }
                AgentEvent::ThinkingDelta(text) => Some(
                    json!({"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":text}}),
                ),
                AgentEvent::ResponseSnapshot(text) => {
                    let delta = text.strip_prefix(&state.text).unwrap_or("").to_owned();
                    if delta.is_empty() {
                        None
                    } else {
                        state.text.push_str(&delta);
                        Some(
                            json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":delta}}),
                        )
                    }
                }
                AgentEvent::ToolCall {
                    id,
                    title,
                    kind,
                    status,
                    location,
                    input,
                    output,
                } => {
                    let id = format!("t{}-{id}", self.turn);
                    let next_status = status.unwrap_or_else(|| "pending".into());
                    let rank = match next_status.as_str() {
                        "completed" | "failed" | "cancelled" => 2,
                        "in_progress" | "paused" => 1,
                        _ => 0,
                    };
                    let existing = state.tools.get(&id).cloned();
                    if existing.as_ref().is_some_and(|(rank, _)| *rank == 2) {
                        return Ok(());
                    }
                    let (rank, status) = match &existing {
                        Some((old_rank, old_status)) if *old_rank > rank => {
                            (*old_rank, old_status.clone())
                        }
                        _ => (rank, next_status),
                    };
                    state.tools.insert(id.clone(), (rank, status.clone()));
                    Some(
                        json!({"sessionUpdate":if self.v2 || existing.is_some() {"tool_call_update"} else {"tool_call"},"toolCallId":id,"title":title,"kind":kind,"status":status,"locations":location.map(|path| vec![json!({"path":path})]),"rawInput":input,"rawOutput":output}),
                    )
                }
                AgentEvent::Plan(entries) => {
                    let entries: Vec<_> = entries.into_iter().enumerate().map(|(i,e)| json!({"id":format!("t{}-{}",self.turn,i),"content":e.content,"priority":e.priority,"status":e.status})).collect();
                    Some(if self.v2 {
                        json!({"sessionUpdate":"plan_update","planId":format!("t{}-plan",self.turn),"entries":entries})
                    } else {
                        json!({"sessionUpdate":"plan","entries":entries})
                    })
                }
                AgentEvent::Usage(usage) => usage_update(&usage),
                // A warning is operational metadata, never part of the reply.
                AgentEvent::Warning(text) => Some(if self.v2 {
                    json!({"sessionUpdate":"notice","severity":"warning","message":text})
                } else {
                    json!({"sessionUpdate":"session_info_update","_meta":{"noko/warning":text}})
                }),
            };
            if let Some(mut update) = update {
                if self.v2
                    && matches!(
                        update.get("sessionUpdate").and_then(Value::as_str),
                        Some("agent_message_chunk" | "agent_thought_chunk")
                    )
                {
                    update["messageId"] =
                        json!(self.message_id(update["sessionUpdate"] == "agent_thought_chunk"));
                }
                self.notify(update)?;
            }
            Ok(())
        })
    }
}
