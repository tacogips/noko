//! Opt-in event and request bridge for in-process runner integrations.

use crate::{
    dispatch::{BackendEventObserver, ObservedBackendEvent},
    stall::watchdog::WatchdogOutcome,
};
use noko_session::{AdapterFuture, SessionId};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use tokio::sync::{broadcast, oneshot};

/// An interaction requested by an adapter.
#[derive(Debug, Clone, PartialEq)]
pub enum Interaction {
    Question {
        prompt: String,
        options: Vec<String>,
    },
    Permission {
        action: String,
        options: Vec<String>,
    },
}

impl Interaction {
    fn options(&self) -> &[String] {
        match self {
            Self::Question { options, .. } | Self::Permission { options, .. } => options,
        }
    }
}

/// Events from an opted-in in-process execution.
#[derive(Debug, Clone, PartialEq)]
pub enum LibraryEvent {
    Session {
        session_id: SessionId,
    },
    Backend(ObservedBackendEvent),
    NodeStarted {
        session_id: SessionId,
    },
    Stall {
        session_id: SessionId,
        outcome: WatchdogOutcome,
    },
    Question {
        session_id: SessionId,
        request_id: String,
        interaction: Interaction,
    },
}

/// Failure to open or resolve an interaction.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum InteractionError {
    #[error("request is already pending")]
    Duplicate,
    #[error("request is not pending")]
    NotPending,
    #[error("answer is not an offered option")]
    InvalidAnswer,
    #[error("request was cancelled")]
    Cancelled,
}

struct Pending {
    options: Vec<String>,
    answer: oneshot::Sender<Value>,
    token: Arc<()>,
}
struct State {
    pending: HashMap<String, Pending>,
}

/// Shared event publisher and answer injection handle. Subscribe before starting the run.
#[derive(Clone)]
pub struct LibraryEvents {
    session_id: SessionId,
    events: broadcast::Sender<LibraryEvent>,
    state: Arc<Mutex<State>>,
}

impl LibraryEvents {
    /// Create a bridge scoped to one session. Slow subscribers receive a lag error.
    #[must_use]
    pub fn new(session_id: SessionId, capacity: usize) -> Self {
        let (events, _) = broadcast::channel(capacity.max(1));
        Self {
            session_id,
            events,
            state: Arc::new(Mutex::new(State {
                pending: HashMap::new(),
            })),
        }
    }
    /// Subscribe to typed events.
    pub fn subscribe(&self) -> broadcast::Receiver<LibraryEvent> {
        self.events.subscribe()
    }
    /// Resolve a pending question or permission once. Offered options are validated when present.
    pub fn answer(&self, request_id: &str, answer: Value) -> Result<(), InteractionError> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let pending = state
            .pending
            .get(request_id)
            .ok_or(InteractionError::NotPending)?;
        let option = answer
            .as_str()
            .or_else(|| answer.get("OptionId").and_then(Value::as_str));
        let text = answer.get("Text").and_then(Value::as_str);
        if !pending.options.is_empty()
            && text.is_none()
            && !option.is_some_and(|s| pending.options.iter().any(|v| v == s))
        {
            return Err(InteractionError::InvalidAnswer);
        }
        let pending = state
            .pending
            .remove(request_id)
            .ok_or(InteractionError::NotPending)?;
        pending
            .answer
            .send(answer)
            .map_err(|_| InteractionError::NotPending)
    }
    /// Publish an interaction and wait for its answer. Dropping the future removes the request.
    pub async fn request(
        &self,
        request_id: impl Into<String>,
        interaction: Interaction,
    ) -> Result<Value, InteractionError> {
        let request_id = request_id.into();
        let (send, receive) = oneshot::channel();
        let token = Arc::new(());
        {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.pending.contains_key(&request_id) {
                return Err(InteractionError::Duplicate);
            }
            state.pending.insert(
                request_id.clone(),
                Pending {
                    options: interaction.options().to_vec(),
                    answer: send,
                    token: token.clone(),
                },
            );
        }
        let _guard = PendingGuard {
            state: self.state.clone(),
            request_id: request_id.clone(),
            token,
        };
        let _ = self.events.send(LibraryEvent::Question {
            session_id: self.session_id.clone(),
            request_id,
            interaction,
        });
        receive.await.map_err(|_| InteractionError::Cancelled)
    }
}
struct PendingGuard {
    state: Arc<Mutex<State>>,
    request_id: String,
    token: Arc<()>,
}
impl Drop for PendingGuard {
    fn drop(&mut self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state
            .pending
            .get(&self.request_id)
            .is_some_and(|pending| Arc::ptr_eq(&pending.token, &self.token))
        {
            state.pending.remove(&self.request_id);
        }
    }
}
impl BackendEventObserver for LibraryEvents {
    fn request<'a>(&'a self, id: String, interaction: Interaction) -> AdapterFuture<'a, Value> {
        Box::pin(async move {
            LibraryEvents::request(self, id, interaction)
                .await
                .map_err(|e| noko_session::AdapterError(e.to_string()))
        })
    }
    fn node_started(&self, session_id: &SessionId) {
        let _ = self.events.send(LibraryEvent::NodeStarted {
            session_id: session_id.clone(),
        });
    }
    fn forward<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        let _ = self.events.send(LibraryEvent::Backend(event.clone()));
        Box::pin(async { Ok(()) })
    }
    fn session_started(&self, session_id: &SessionId) {
        let _ = self.events.send(LibraryEvent::Session {
            session_id: session_id.clone(),
        });
    }
    fn stalled(&self, session_id: &SessionId, outcome: WatchdogOutcome) {
        let _ = self.events.send(LibraryEvent::Stall {
            session_id: session_id.clone(),
            outcome,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[tokio::test]
    async fn answers_questions_and_permissions_once() {
        let bridge = LibraryEvents::new(SessionId::new("session").unwrap(), 8);
        let mut events = bridge.subscribe();
        for interaction in [
            Interaction::Question {
                prompt: "why".into(),
                options: vec![],
            },
            Interaction::Permission {
                action: "write".into(),
                options: vec!["allow".into()],
            },
        ] {
            let cloned = bridge.clone();
            let task = tokio::spawn(async move { cloned.request("id", interaction).await });
            assert!(matches!(
                events.recv().await.unwrap(),
                LibraryEvent::Question { .. }
            ));
            if bridge.state.lock().unwrap().pending["id"]
                .options
                .is_empty()
            {
                bridge.answer("id", json!("text")).unwrap();
                assert_eq!(task.await.unwrap().unwrap(), json!("text"));
            } else {
                assert_eq!(
                    bridge.answer("id", json!("wrong")),
                    Err(InteractionError::InvalidAnswer)
                );
                bridge.answer("id", json!("allow")).unwrap();
                assert_eq!(task.await.unwrap().unwrap(), json!("allow"));
            }
            assert_eq!(
                bridge.answer("id", json!("allow")),
                Err(InteractionError::NotPending)
            );
        }
    }
    #[tokio::test]
    async fn observer_emits_session_and_stall() {
        let id = SessionId::new("session").unwrap();
        let bridge = LibraryEvents::new(id.clone(), 4);
        let mut events = bridge.subscribe();
        bridge.session_started(&id);
        bridge.stalled(&id, WatchdogOutcome::Rerun);
        assert_eq!(
            events.recv().await.unwrap(),
            LibraryEvent::Session {
                session_id: id.clone()
            }
        );
        assert_eq!(
            events.recv().await.unwrap(),
            LibraryEvent::Stall {
                session_id: id,
                outcome: WatchdogOutcome::Rerun
            }
        );
    }
}
