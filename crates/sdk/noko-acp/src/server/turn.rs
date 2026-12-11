//! Serialized state transitions for v2 prompt admission.
use std::collections::{HashMap, VecDeque};

use crate::wire::{AcpError, ErrorCode};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Submission {
    Inserted(u64),
    Held(u64),
}

/// Own this state behind the session mutex to make admission and cancellation atomic.
#[derive(Debug, Default)]
pub struct TurnCoordinator {
    next_id: u64,
    running: bool,
    closed: bool,
    held: VecDeque<(u64, Option<String>)>,
    inserted: HashMap<String, u64>,
    interrupt_requested: bool,
}

impl TurnCoordinator {
    pub fn submit_prompt(&mut self, key: Option<&str>) -> Result<Submission, AcpError> {
        if key.is_some_and(|key| key.is_empty() || key.chars().count() > 255) {
            return Err(AcpError::new(
                ErrorCode::InvalidParams,
                "invalid idempotency key",
            ));
        }
        if let Some(key) = key {
            if let Some(id) = self.inserted.get(key) {
                return Ok(Submission::Inserted(*id));
            }
            if let Some((id, _)) = self
                .held
                .iter()
                .find(|(_, held_key)| held_key.as_deref() == Some(key))
            {
                return Ok(Submission::Held(*id));
            }
        }
        if self.closed {
            return Err(AcpError::new(
                ErrorCode::InvalidRequest,
                "session is closed or deleted",
            ));
        }
        let id = self.next_id;
        self.next_id = self.next_id.checked_add(1).ok_or_else(|| {
            AcpError::new(ErrorCode::InternalError, "message identifier exhausted")
        })?;
        if self.running || !self.held.is_empty() {
            self.held.push_back((id, key.map(str::to_owned)));
            Ok(Submission::Held(id))
        } else {
            self.running = true;
            if let Some(key) = key {
                self.inserted.insert(key.to_owned(), id);
            }
            Ok(Submission::Inserted(id))
        }
    }

    /// Prevent new prompt submissions after the session closes or is deleted.
    pub fn close(&mut self) {
        self.closed = true;
    }

    /// Returns true only when a held submission was withdrawn.
    pub fn cancel_before_insert(&mut self, id: u64) -> bool {
        if let Some(index) = self.held.iter().position(|(held_id, _)| *held_id == id) {
            self.held.remove(index);
            true
        } else {
            false
        }
    }

    /// An already inserted result remains settled despite later cancellation.
    #[must_use]
    pub const fn cancel_after_insert(id: u64) -> Submission {
        Submission::Inserted(id)
    }

    /// Withdraw held prompts and request interruption of any active turn.
    pub fn handle_session_cancel(&mut self) -> Vec<u64> {
        self.interrupt_requested |= self.running;
        self.held.drain(..).map(|(id, _)| id).collect()
    }

    /// Record the idle boundary and insert the oldest held prompt.
    pub fn dequeue_at_idle(&mut self) -> Option<u64> {
        self.running = false;
        self.interrupt_requested = false;
        let (id, key) = self.held.pop_front()?;
        self.running = true;
        if let Some(key) = key {
            self.inserted.insert(key, id);
        }
        Some(id)
    }

    #[must_use]
    pub const fn interrupt_requested(&self) -> bool {
        self.interrupt_requested
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fifo_dedup_and_cancellation_respect_insertion() {
        let mut turns = TurnCoordinator::default();
        assert_eq!(
            turns.submit_prompt(Some("a")).unwrap(),
            Submission::Inserted(0)
        );
        assert_eq!(turns.submit_prompt(Some("b")).unwrap(), Submission::Held(1));
        assert_eq!(turns.submit_prompt(Some("b")).unwrap(), Submission::Held(1));
        assert_eq!(turns.submit_prompt(Some("c")).unwrap(), Submission::Held(2));
        assert!(turns.cancel_before_insert(1));
        assert!(!turns.cancel_before_insert(1));
        assert_eq!(turns.dequeue_at_idle(), Some(2));
        assert_eq!(
            TurnCoordinator::cancel_after_insert(2),
            Submission::Inserted(2)
        );
        assert_eq!(
            turns.submit_prompt(Some("c")).unwrap(),
            Submission::Inserted(2)
        );
        assert_eq!(turns.submit_prompt(Some("d")).unwrap(), Submission::Held(3));
        assert_eq!(turns.handle_session_cancel(), vec![3]);
        assert!(turns.interrupt_requested());
    }

    #[test]
    fn closed_or_deleted_sessions_reject_new_prompts_but_replay_settled_keys() {
        let mut turns = TurnCoordinator::default();
        assert_eq!(
            turns.submit_prompt(Some("old")).unwrap(),
            Submission::Inserted(0)
        );
        turns.close();
        assert_eq!(
            turns.submit_prompt(Some("old")).unwrap(),
            Submission::Inserted(0)
        );
        assert_eq!(
            turns.submit_prompt(Some("new")).unwrap_err().code,
            ErrorCode::InvalidRequest.value()
        );
    }

    #[test]
    fn validates_idempotency_key() {
        let mut turns = TurnCoordinator::default();
        assert_eq!(turns.submit_prompt(Some("")).unwrap_err().code, -32602);
        assert_eq!(
            turns
                .submit_prompt(Some(&"x".repeat(256)))
                .unwrap_err()
                .code,
            -32602
        );
    }
}
