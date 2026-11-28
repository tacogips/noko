use crate::{
    core::{AgentError, AgentEvent},
    executor::{BoxFuture, EventSink},
};
use noko_acp::conn::Conn;
use serde_json::{Value, json};
use std::collections::HashMap;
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
    v2: bool,
    state: Mutex<StreamState>,
}
impl StreamBridge {
    pub fn new(conn: Conn, session_id: String, turn: u64) -> Self {
        Self {
            conn,
            session_id,
            turn,
            v2: false,
            state: Mutex::new(StreamState::default()),
        }
    }
    pub fn with_version(mut self, v2: bool) -> Self {
        self.v2 = v2;
        self
    }
    fn notify(&self, update: Value) -> Result<(), AgentError> {
        self.conn
            .notify(
                "session/update",
                json!({"sessionId":self.session_id,"update":update}),
            )
            .map_err(|e| AgentError::Internal(e.message))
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
impl EventSink for StreamBridge {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            let mut state = self.state.lock().await;
            let update = match event {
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
                AgentEvent::Usage(usage) => match (usage.context_used, usage.context_window) {
                    (Some(used), Some(size)) => {
                        Some(json!({"sessionUpdate":"usage_update","used":used,"size":size}))
                    }
                    _ => None,
                },
                AgentEvent::Warning(text) => Some(
                    json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}),
                ),
            };
            if let Some(mut update) = update {
                if self.v2
                    && matches!(
                        update.get("sessionUpdate").and_then(Value::as_str),
                        Some("agent_message_chunk" | "agent_thought_chunk")
                    )
                {
                    update["messageId"] = json!(format!("m{}", self.turn));
                }
                self.notify(update)?;
            }
            Ok(())
        })
    }
}
