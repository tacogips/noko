//! Fenced access to the current app-server turn.
use std::{future::Future, sync::Mutex, task::Poll};

use noko_acp::conn::Conn;
use serde_json::{Value, json};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

use crate::{
    core::AgentError,
    executor::{BoxFuture, LiveFollowUp, LiveTurnIdentity},
};

#[derive(Default)]
struct State {
    active: Option<(LiveTurnIdentity, Conn, CancellationToken)>,
    completed: Vec<(Option<String>, Option<String>)>,
    overflow: bool,
}

impl State {
    fn retire_active(&mut self) {
        if let Some((_, _, cancel)) = self.active.take() {
            cancel.cancel();
        }
    }
}

pub(super) struct LiveTurn {
    state: Mutex<State>,
    updates: watch::Sender<Option<LiveTurnIdentity>>,
}

impl Default for LiveTurn {
    fn default() -> Self {
        let (updates, _) = watch::channel(None);
        Self {
            state: Mutex::new(State::default()),
            updates,
        }
    }
}

impl LiveTurn {
    pub(super) fn begin(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.retire_active();
            state.completed.clear();
            state.overflow = false;
            self.updates.send_replace(None);
        }
    }

    pub(super) fn activate(
        &self,
        identity: LiveTurnIdentity,
        conn: Conn,
        cancel: CancellationToken,
    ) {
        if let Ok(mut state) = self.state.lock() {
            let completed = state.completed.iter().any(|(thread, turn)| {
                thread
                    .as_deref()
                    .is_none_or(|id| id == identity.thread_id())
                    && turn.as_deref().is_none_or(|id| id == identity.turn_id())
            });
            if !state.overflow && !completed && !cancel.is_cancelled() {
                state.retire_active();
                state.active = Some((identity.clone(), conn, cancel.child_token()));
                self.updates.send_replace(Some(identity));
            }
        }
    }

    pub(super) fn complete(&self, params: &Value) {
        let thread = params
            .get("threadId")
            .and_then(Value::as_str)
            .map(str::to_owned);
        let turn = params
            .pointer("/turn/id")
            .or_else(|| params.get("turnId"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        if let Ok(mut state) = self.state.lock() {
            let matches = state.active.as_ref().is_some_and(|(id, _, _)| {
                thread.as_deref().is_none_or(|v| v == id.thread_id())
                    && turn.as_deref().is_none_or(|v| v == id.turn_id())
            });
            if matches {
                state.retire_active();
                self.updates.send_replace(None);
            }
            if state.completed.len() < 256 {
                state.completed.push((thread, turn));
            } else {
                state.overflow = true;
                state.retire_active();
                self.updates.send_replace(None);
            }
        }
    }

    pub(super) fn clear(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.retire_active();
            self.updates.send_replace(None);
        }
    }
}

impl LiveFollowUp for LiveTurn {
    fn subscribe(&self) -> watch::Receiver<Option<LiveTurnIdentity>> {
        self.updates.subscribe()
    }

    fn send<'a>(
        &'a self,
        identity: &'a LiveTurnIdentity,
        message: &'a str,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<(), AgentError>> {
        Box::pin(async move {
            let (conn, turn_cancel) = {
                let state = self
                    .state
                    .lock()
                    .map_err(|_| AgentError::Internal("live turn lock poisoned".into()))?;
                match &state.active {
                    Some((active, conn, turn_cancel))
                        if active == identity
                            && !turn_cancel.is_cancelled()
                            && !cancel.is_cancelled() =>
                    {
                        (conn.clone(), turn_cancel.clone())
                    }
                    _ => return Err(AgentError::InvalidParams("live turn unavailable".into())),
                }
            };
            let call = conn.call_with_admission_cancel(
                &cancel,
                &turn_cancel,
                "turn/steer",
                json!({
                    "threadId": identity.thread_id(), "expectedTurnId": identity.turn_id(),
                    "input": [{"type":"text", "text":message}]
                }),
            );
            tokio::pin!(call);
            let guarded = std::future::poll_fn(|cx| {
                let Ok(state) = self.state.lock() else {
                    return Poll::Ready(Err(AgentError::Internal(
                        "live turn lock poisoned".into(),
                    )));
                };
                if cancel.is_cancelled()
                    || turn_cancel.is_cancelled()
                    || !state
                        .active
                        .as_ref()
                        .is_some_and(|(active, _, _)| active == identity)
                {
                    return Poll::Ready(Err(AgentError::InvalidParams(
                        "live turn unavailable".into(),
                    )));
                }
                call.as_mut().poll(cx).map(|result| {
                    result.map_err(|error| AgentError::Transport {
                        code: error.code,
                        message: error.message,
                        unknown_outcome: true,
                    })
                })
            });
            tokio::select! {
                biased;
                () = cancel.cancelled() => Err(AgentError::Cancelled),
                () = turn_cancel.cancelled() => Err(AgentError::Cancelled),
                result = guarded => result.map(|_| ()),
            }
        })
    }
}
