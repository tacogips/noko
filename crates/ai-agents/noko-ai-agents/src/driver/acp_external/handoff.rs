//! Host-injected handoff queue for the executor's single ACP prompt.
use std::sync::{Arc, Mutex};
use tokio::sync::oneshot;

use crate::executor::BoxFuture;

/// Error returned when a session cannot accept a handoff.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandoffError {
    /// The only prompt has started, or a handoff is already queued.
    Busy,
    /// The handoff exceeds the remaining prompt capacity.
    TooLarge,
    /// The session ended before delivery completed.
    Closed,
}

type DeliveryAcknowledgement = oneshot::Sender<Result<(), HandoffError>>;

struct Pending {
    text: String,
    completion: DeliveryAcknowledgement,
}
#[derive(Default)]
struct State {
    started: bool,
    closed: bool,
    pending: Option<Pending>,
}

/// A handle that accepts one handoff before the executor begins its prompt.
#[derive(Clone, Default)]
pub struct HandoffQueue(Arc<Mutex<State>>);

impl HandoffQueue {
    /// Queue redacted text and wait until the ACP prompt completes successfully.
    pub async fn deliver(&self, text: String) -> Result<(), HandoffError> {
        let (completion, result) = oneshot::channel();
        {
            let mut state = self.0.lock().map_err(|_| HandoffError::Closed)?;
            if state.closed {
                return Err(HandoffError::Closed);
            }
            if state.started || state.pending.is_some() {
                return Err(HandoffError::Busy);
            }
            state.pending = Some(Pending { text, completion });
        }
        result.await.map_err(|_| HandoffError::Closed)?
    }

    pub(super) fn start(
        &self,
        max_text_bytes: Option<usize>,
    ) -> Result<Option<(String, DeliveryAcknowledgement)>, HandoffError> {
        let mut state = self.0.lock().map_err(|_| HandoffError::Closed)?;
        if state.closed || state.started {
            return Err(HandoffError::Closed);
        }
        state.started = true;
        Ok(state.pending.take().and_then(|p| {
            if p.completion.is_closed() {
                None
            } else if max_text_bytes.is_none_or(|max| p.text.len() > max) {
                let _ = p.completion.send(Err(HandoffError::TooLarge));
                None
            } else {
                Some((p.text, p.completion))
            }
        }))
    }

    pub(super) fn close(&self) {
        if let Ok(mut state) = self.0.lock() {
            state.closed = true;
            state.pending = None;
        }
    }
}

/// Host authority that registers an attested session and returns its drop guard.
pub trait HandoffRegistrar: Send + Sync {
    /// Register the session with its host-validated policy and delivery queue.
    fn register<'a>(
        &'a self,
        session_id: &'a str,
        backend: super::AcpBackend,
        queue: HandoffQueue,
    ) -> BoxFuture<'a, Result<Box<dyn Send + Sync>, crate::core::AgentError>>;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn delivery_is_acknowledged_only_after_prompt_completion() {
        let queue = HandoffQueue::default();
        let sender = queue.clone();
        let task = tokio::spawn(async move { sender.deliver("redacted".into()).await });
        tokio::task::yield_now().await;
        let (text, ack) = queue.start(Some(100)).unwrap().unwrap();
        assert_eq!(text, "redacted");
        assert!(!task.is_finished());
        assert_eq!(queue.deliver("late".into()).await, Err(HandoffError::Busy));
        ack.send(Ok(())).unwrap();
        assert_eq!(task.await.unwrap(), Ok(()));
    }

    #[tokio::test]
    async fn closing_fails_queued_delivery() {
        let queue = HandoffQueue::default();
        let sender = queue.clone();
        let task = tokio::spawn(async move { sender.deliver("redacted".into()).await });
        tokio::task::yield_now().await;
        queue.close();
        assert_eq!(task.await.unwrap(), Err(HandoffError::Closed));
    }

    #[tokio::test]
    async fn oversized_handoff_is_rejected_without_disrupting_prompt() {
        let queue = HandoffQueue::default();
        let sender = queue.clone();
        let task = tokio::spawn(async move { sender.deliver("oversized".into()).await });
        tokio::task::yield_now().await;
        assert!(queue.start(Some(3)).unwrap().is_none());
        assert_eq!(task.await.unwrap(), Err(HandoffError::TooLarge));
    }

    #[tokio::test]
    async fn no_remaining_capacity_rejects_handoff() {
        let queue = HandoffQueue::default();
        let sender = queue.clone();
        let task = tokio::spawn(async move { sender.deliver(String::new()).await });
        tokio::task::yield_now().await;
        assert!(queue.start(None).unwrap().is_none());
        assert_eq!(task.await.unwrap(), Err(HandoffError::TooLarge));
    }
}
