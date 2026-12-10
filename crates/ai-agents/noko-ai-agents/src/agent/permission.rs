use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use noko_acp::conn::Conn;
use noko_clock::Clock;
use serde_json::{Value, json};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

use crate::{
    core::{PermissionDecision, PermissionMode, PermissionOptionKind, PermissionPrompt},
    executor::{BoxFuture, ClientHandle},
};

/// The permission admission and taint state belongs to one ACP connection.
#[derive(Clone)]
pub struct ConnState {
    pub conn: Conn,
    pub permission_slot: Arc<Semaphore>,
    pub permission_abandoned: Arc<AtomicBool>,
}

impl ConnState {
    pub fn new(conn: Conn) -> Self {
        Self {
            conn,
            permission_slot: Arc::new(Semaphore::new(1)),
            permission_abandoned: Arc::new(AtomicBool::new(false)),
        }
    }
}

/// Bridges vendor permission prompts to the owning ACP connection.
pub struct PermissionBridge {
    pub state: ConnState,
    pub session_id: String,
    pub mode: PermissionMode,
    pub v2: bool,
    pub clock: Arc<dyn Clock>,
    pub cancel_grace: Duration,
    pub allowed_tool_kinds: std::collections::BTreeSet<String>,
}

impl PermissionBridge {
    fn state_update(&self, state: &str) {
        if self.v2 {
            let _ = self.state.conn.notify("session/update", json!({"sessionId":self.session_id,"update":{"sessionUpdate":"state_update","state":state}}));
        }
    }
}

impl ClientHandle for PermissionBridge {
    fn allows_tool_kind(&self, kind: &str) -> bool {
        self.allowed_tool_kinds.contains(kind)
    }

    fn request_question(
        &self,
        cancel: CancellationToken,
        prompt: String,
        options: Vec<String>,
    ) -> BoxFuture<'_, Option<String>> {
        Box::pin(async move {
            if self.mode == PermissionMode::None || cancel.is_cancelled() {
                return None;
            }
            let permit = tokio::select! {
                biased;
                () = cancel.cancelled() => return None,
                permit = self.state.permission_slot.acquire() => permit.ok()?,
            };
            if self.state.permission_abandoned.load(Ordering::Acquire) || cancel.is_cancelled() {
                return None;
            }
            self.state_update("requires_action");
            let req_cancel = CancellationToken::new();
            let call = self.state.conn.call(
                &req_cancel,
                "session/request_question",
                json!({"sessionId": self.session_id, "prompt": prompt, "options": options}),
            );
            tokio::pin!(call);
            let reply = tokio::select! {
                biased;
                () = cancel.cancelled() => {
                    req_cancel.cancel();
                    tokio::select! {
                        result = &mut call => Some(result),
                        () = self.clock.sleep(self.cancel_grace) => { self.state.permission_abandoned.store(true, Ordering::Release); None }
                    }
                },
                result = &mut call => Some(result),
            };
            self.state_update("running");
            drop(permit);
            if cancel.is_cancelled() {
                return None;
            }
            reply.and_then(Result::ok).and_then(|value| {
                value
                    .get("answer")
                    .and_then(|v| v.as_str().or_else(|| v.get("Text").and_then(Value::as_str)))
                    .map(str::to_owned)
            })
        })
    }

    fn request_permission(
        &self,
        cancel: CancellationToken,
        prompt: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async move {
            if self.mode == PermissionMode::None || cancel.is_cancelled() {
                return PermissionDecision::Cancelled;
            }
            let permit = tokio::select! {
                biased;
                () = cancel.cancelled() => return PermissionDecision::Cancelled,
                permit = self.state.permission_slot.acquire() => match permit {
                    Ok(permit) => permit,
                    Err(_) => return PermissionDecision::Cancelled,
                },
            };
            if self.state.permission_abandoned.load(Ordering::Acquire) || cancel.is_cancelled() {
                drop(permit);
                return PermissionDecision::Cancelled;
            }
            let options: Vec<Value> = prompt
                .options
                .iter()
                .map(|option| {
                    let kind = match &option.kind {
                        PermissionOptionKind::AllowOnce => "allow_once",
                        PermissionOptionKind::AllowAlways => "allow_always",
                        PermissionOptionKind::RejectOnce => "reject_once",
                        PermissionOptionKind::RejectAlways => "reject_always",
                        PermissionOptionKind::Other(kind) => kind,
                    };
                    json!({"optionId": option.id, "name": option.name, "kind": kind})
                })
                .collect();
            let params = json!({"sessionId":self.session_id,"toolCall":{"toolCallId":prompt.tool_call_id,"title":prompt.title,"kind":prompt.kind,"rawInput":prompt.raw_input},"options":options});
            self.state_update("requires_action");
            let req_cancel = CancellationToken::new();
            let call = self
                .state
                .conn
                .call(&req_cancel, "session/request_permission", params);
            tokio::pin!(call);
            let reply = tokio::select! {
                biased;
                () = cancel.cancelled() => {
                    req_cancel.cancel();
                    tokio::select! {
                        result = &mut call => Some(result),
                        () = self.clock.sleep(self.cancel_grace) => {
                            self.state.permission_abandoned.store(true, Ordering::Release);
                            None
                        }
                    }
                }
                result = &mut call => Some(result),
            };
            self.state_update("running");
            drop(permit);
            if cancel.is_cancelled() {
                return PermissionDecision::Cancelled;
            }
            reply
                .and_then(Result::ok)
                .and_then(|value| {
                    let outcome = value.get("outcome")?;
                    if outcome.get("outcome")?.as_str()? != "selected" {
                        return None;
                    }
                    let id = outcome.get("optionId")?.as_str()?;
                    prompt
                        .options
                        .iter()
                        .any(|option| option.id == id)
                        .then(|| PermissionDecision::Selected(id.to_owned()))
                })
                .unwrap_or(PermissionDecision::Cancelled)
        })
    }
}
